//! `x-ymir/files/find` and `x-ymir/symbols/find` off the runner's thread. Each find runs on its
//! own thread with the FIND_MS_MAX deadline and the cancel flag of the close; the runner's loop
//! takes the ended finds and replies. So a slow backend (fff's first scan of a large project, a
//! slow rg, a long walk) holds only its own thread: the loop never waits on a search.

const Finds = @This();

const std = @import("std");
const assert = std.debug.assert;
const harness_files = @import("../harness/files.zig");
const Searcher = @import("../search/backends.zig");
const Stop = @import("../search/stop.zig");
const Wake = @import("agent.zig").Wake;
const symbols = @import("symbols.zig");
const Store = @import("../syntax/installer.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const PolicyGate = @import("../policy/gate.zig");

gpa: std.mem.Allocator,
io: std.Io,
searcher: ?*Searcher,
/// Policy gate for path-query read checks; outlives the finds (threads join in `destroy`).
gate: ?*PolicyGate,
/// The project folder; owned.
root: []const u8,
/// User home folder for `@~/` queries; owned.
home: []const u8,
/// The outlines of the symbol finds; shared by their threads.
trees: TreeFinder,
/// Set at `destroy`: every running find ends at its next stop check.
cancel: std.atomic.Value(bool) = .init(false),
slots: [SLOTS_MAX]Slot,

/// The most finds that run at once; one more is refused as overloaded.
pub const SLOTS_MAX = 4;
/// The longest one find runs; fff's first scan goes on after it.
pub const FIND_MS_MAX: u64 = 2_000;

pub const Outcome = union(enum) {
    found: harness_files.Ranked,
    symbols: symbols.Found,
    /// The deadline (or the close) ended the search.
    stopped: Stop.Error,
    out_of_memory,
};

/// What a find looks for: the project's files, or the definitions of a mention.
pub const Kind = enum { files, symbols };

pub const Request = struct {
    /// The JSON-RPC id as it came.
    id: []const u8,
    kind: Kind = .files,
    query: []const u8,
    limit: u32,
    /// `symbols`: the mention's path, relative to the root; empty: the whole project.
    path: []const u8 = "",
    /// `files`: pre-resolved and policy-checked path query; null for normal project search.
    path_query: ?harness_files.PathQuery = null,
};

pub const StartError = error{ OutOfMemory, Busy };

const State = enum(u8) { idle, running, ended };

const Slot = struct {
    state: std.atomic.Value(State) = .init(.idle),
    thread: ?std.Thread = null,
    /// The request's copies and the outcome; reset when the slot is released.
    arena: std.heap.ArenaAllocator,
    request: Request = .{ .id = "", .query = "", .limit = 1 },
    stop: Stop,
    wake: Wake = .none,
    outcome: Outcome = .out_of_memory,
};

/// The finds of `root` with `searcher` (null: the walk alone) and the grammars of `store`
/// (null: the built-ins). The searcher and the store outlive them.
pub fn create(
    gpa: std.mem.Allocator,
    io: std.Io,
    searcher: ?*Searcher,
    store: ?*Store,
    root: []const u8,
    home: []const u8,
    gate: ?*PolicyGate,
) error{OutOfMemory}!*Finds {
    assert(root.len > 0);
    const finds = try gpa.create(Finds);
    errdefer gpa.destroy(finds);
    const root_copy = try gpa.dupe(u8, root);
    errdefer gpa.free(root_copy);
    const home_copy = try gpa.dupe(u8, home);
    errdefer gpa.free(home_copy);
    finds.* = .{
        .gpa = gpa,
        .io = io,
        .searcher = searcher,
        .gate = gate,
        .root = root_copy,
        .home = home_copy,
        .trees = .{ .io = io, .store = store },
        .slots = undefined,
    };
    for (&finds.slots) |*slot| slot.* = .{ .arena = .init(gpa), .stop = .{ .io = io } };
    return finds;
}

/// Cancels the running finds, waits for their threads and frees everything.
pub fn destroy(finds: *Finds) void {
    finds.cancel.store(true, .release);
    for (&finds.slots) |*slot| {
        if (slot.thread) |thread| thread.join();
        slot.arena.deinit();
    }
    finds.trees.deinit();
    finds.gpa.free(finds.home);
    finds.gpa.free(finds.root);
    finds.gpa.destroy(finds);
}

/// Starts `request` on a free slot; `wake` is called from the find's thread at its end.
/// error.Busy: SLOTS_MAX finds run, or no thread starts.
pub fn start(finds: *Finds, request: Request, wake: Wake) StartError!void {
    assert(request.limit >= 1);
    const index = for (&finds.slots, 0..) |*slot, index| {
        if (slot.state.load(.acquire) == .idle) break index;
    } else return error.Busy;
    const slot = &finds.slots[index];
    assert(slot.thread == null);
    const arena = slot.arena.allocator();
    errdefer _ = slot.arena.reset(.retain_capacity);
    const path_query: ?harness_files.PathQuery = if (request.path_query) |pq| .{
        .base = try arena.dupe(u8, pq.base),
        .prefix = try arena.dupe(u8, pq.prefix),
        .rest = try arena.dupe(u8, pq.rest),
        .wide = pq.wide,
    } else null;
    slot.request = .{
        .id = try arena.dupe(u8, request.id),
        .kind = request.kind,
        .query = try arena.dupe(u8, request.query),
        .limit = request.limit,
        .path = try arena.dupe(u8, request.path),
        .path_query = path_query,
    };
    // The deadline counts from the request, not from the thread's start.
    slot.stop = .after_ms(finds.io, &finds.cancel, FIND_MS_MAX);
    slot.wake = wake;
    slot.outcome = .out_of_memory;
    slot.state.store(.running, .release);
    slot.thread = std.Thread.spawn(.{}, run, .{ finds, @as(u32, @intCast(index)) }) catch {
        slot.state.store(.idle, .release);
        return error.Busy;
    };
}

/// The index of an ended find, its thread joined; null: none. `release` frees it.
pub fn ended(finds: *Finds) ?u32 {
    for (&finds.slots, 0..) |*slot, index| {
        if (slot.state.load(.acquire) != .ended) continue;
        slot.thread.?.join();
        slot.thread = null;
        return @intCast(index);
    }
    return null;
}

pub fn request_of(finds: *const Finds, index: u32) Request {
    assert(finds.slots[index].state.load(.acquire) == .ended);
    return finds.slots[index].request;
}

pub fn outcome_of(finds: *const Finds, index: u32) Outcome {
    assert(finds.slots[index].state.load(.acquire) == .ended);
    return finds.slots[index].outcome;
}

/// Frees an ended find's slot for the next request.
pub fn release(finds: *Finds, index: u32) void {
    const slot = &finds.slots[index];
    assert(slot.state.load(.acquire) == .ended);
    assert(slot.thread == null);
    _ = slot.arena.reset(.retain_capacity);
    slot.state.store(.idle, .release);
}

/// A find's thread: the search, then the outcome, then the wake.
fn run(finds: *Finds, index: u32) void {
    const slot = &finds.slots[index];
    assert(slot.state.load(.acquire) == .running);
    const request = slot.request;
    const arena = slot.arena.allocator();
    slot.outcome = switch (request.kind) {
        .files => files: {
            const search: harness_files.Search = .{
                .searcher = finds.searcher,
                .stop = slot.stop,
                .home = finds.home,
                .policy_gate = finds.gate,
                .path_query = request.path_query,
            };
            break :files if (harness_files.ranked_files(
                arena,
                finds.io,
                search,
                finds.root,
                request.query,
                request.limit,
            )) |found|
                .{ .found = found }
            else |err| switch (err) {
                error.OutOfMemory => .out_of_memory,
                error.Canceled, error.Timeout => |stop| .{ .stopped = stop },
            };
        },
        .symbols => if (symbols.search(arena, finds.io, &finds.trees, .{
            .root = finds.root,
            .path = request.path,
            .query = request.query,
        }, &finds.cancel)) |found|
            .{ .symbols = found }
        else |err| switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.Canceled => .{ .stopped = error.Canceled },
        },
    };
    // The slot may be released as soon as it is marked ended: read the wake first.
    const wake = slot.wake;
    slot.state.store(.ended, .release);
    wake.call();
}
