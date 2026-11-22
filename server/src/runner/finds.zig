//! `x-ymir/files/find` off the runner's thread. Each find runs on its own thread with the
//! FIND_MS_MAX deadline and the cancel flag of the close; the runner's loop takes the ended finds
//! and replies. So a slow backend (fff's first scan of a large project, a slow rg, a long walk)
//! holds only its own thread: the loop never waits on a search.

const std = @import("std");
const assert = std.debug.assert;
const harness_files = @import("../harness/files.zig");
const backends = @import("../search/backends.zig");
const Stop = @import("../search/stop.zig").Stop;
const Wake = @import("agent.zig").Wake;

/// The most finds that run at once; one more is refused as overloaded.
pub const SLOTS_MAX = 4;
/// The longest one find runs; fff's first scan goes on after it.
pub const FIND_MS_MAX: u64 = 2_000;

pub const Outcome = union(enum) {
    found: harness_files.Ranked,
    /// The deadline (or the close) ended the search.
    stopped: Stop.Error,
    out_of_memory,
};

pub const Request = struct {
    /// The JSON-RPC id as it came.
    id: []const u8,
    query: []const u8,
    limit: u32,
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

pub const Finds = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    searcher: ?*backends.Searcher,
    /// The project folder; owned.
    root: []const u8,
    /// Set at `destroy`: every running find ends at its next stop check.
    cancel: std.atomic.Value(bool) = .init(false),
    slots: [SLOTS_MAX]Slot,

    /// The finds of `root` with `searcher` (null: the walk alone). The searcher outlives them.
    pub fn create(gpa: std.mem.Allocator, io: std.Io, searcher: ?*backends.Searcher, root: []const u8) error{OutOfMemory}!*Finds {
        assert(root.len > 0);
        const finds = try gpa.create(Finds);
        errdefer gpa.destroy(finds);
        finds.* = .{ .gpa = gpa, .io = io, .searcher = searcher, .root = try gpa.dupe(u8, root), .slots = undefined };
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
        slot.request = .{ .id = try arena.dupe(u8, request.id), .query = try arena.dupe(u8, request.query), .limit = request.limit };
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
        const search: harness_files.Search = .{ .searcher = finds.searcher, .stop = slot.stop };
        const request = slot.request;
        slot.outcome = if (harness_files.ranked_files(slot.arena.allocator(), finds.io, search, finds.root, request.query, request.limit)) |found|
            .{ .found = found }
        else |err| switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.Canceled, error.Timeout => |stop| .{ .stopped = stop },
        };
        // The slot may be released as soon as it is marked ended: read the wake first.
        const wake = slot.wake;
        slot.state.store(.ended, .release);
        wake.call();
    }
};
