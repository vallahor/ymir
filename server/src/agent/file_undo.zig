//! File undo of the main session. Before each batch of a turn that may write, and after it, the
//! work tree goes into the project's snapshot store under `<root>/.ymir/local/snapshots`
//! (snapshot_store.zig). The three conditions: which batch may write, which agent takes
//! snapshots, and which folder is the root of the store. `Undo` holds them on the turn loop's
//! hooks, and puts the files of the newest turn back (`undo_files`, `history`).
//!
//! The file undo snapshots of one agent, on the turn loop's hooks: before the first batch of a
//! turn that may write, the group's `before` state; before each such batch its own state, and
//! after it the group's `after` state and `files` blob. A file goes back to its state before
//! the first batch that changed it. The hooks run on the agent's task thread; `undo` and
//! `history` run on the runner's thread between turns. `mutex` guards the store and the turn.
//! A failed snapshot does not stop the turn: the first failure is logged, the next ones are
//! counted.

const Undo = @This();

const std = @import("std");
const assert = std.debug.assert;
const tools = @import("tools.zig");
const catalog = @import("../harness/catalog.zig");
const paths = @import("../platform/paths.zig");
const Store = @import("snapshot_store.zig");
const rewind = @import("rewind.zig");

gpa: std.mem.Allocator,
io: std.Io,
/// Null: this agent takes no snapshots.
store: ?Store,
mutex: std.Io.Mutex = .init,
jobs: Jobs = .{},
/// The group of the running turn's snapshots once it wrote; null: no write yet.
group_ns: ?u64 = null,
/// The newest group of this agent: a new group is later, also within one clock tick.
last_group_ns: u64 = 0,
/// The state after ymir's last writing batch of the turn.
after: ?TreeId = null,
/// The state before the open writing batch.
pre: ?TreeId = null,
/// A background job ran when the open batch began.
background: bool = false,
/// The state of the last checkpoint: a rewind with files goes back to it.
checkpoint_tree: ?TreeId = null,
/// The state ymir knows last: after its last writing batch, checkpoint or rewind. What
/// changed since changed outside ymir. It outlives the turn.
known: ?TreeId = null,
/// The files the turn changed; the keys are owned.
turn: std.array_hash_map.String(TurnFile) = .empty,
taken: u32 = 0,
failures: u32 = 0,
failure_logged: bool = false,
/// The store's prune ran or is not wanted (once per agent, after its first turn that took a
/// snapshot, when the turn's end went out: no turn waits for it). A store that this agent's
/// first snapshot makes is not pruned by this agent: a new store has nothing old to prune.
pruned: bool = false,

/// A batch with a call that may change files: a catalog tool outside the read lane (write,
/// edit, bash), or `codemode`. Another tool outside the catalog (an MCP tool) does not count.
pub fn snap_writes(calls: []const tools.Call) bool {
    for (calls) |call| {
        if (std.mem.eql(u8, call.name, "codemode")) return true;
        const kind = catalog.kind_of(call.name) orelse continue;
        if (catalog.lane_of(kind) != .read) return true;
    }
    return false;
}

/// What decides whether an agent takes snapshots.
pub const Agent = struct {
    /// A subagent works in its own worktree.
    subagent: bool,
    oracle: bool,
    /// The working folder.
    cwd: []const u8,
    /// The value of `HOME`; null: not set.
    home: ?[]const u8,
    /// The value of `YMIR_SNAPSHOTS`; null: not set.
    snapshots: ?[]const u8,
};

/// Snapshots for this agent: not a subagent and not an oracle, a working folder that is not empty,
/// `/` or `$HOME`, and `YMIR_SNAPSHOTS` is not `0`.
pub fn snap_wanted(agent: Agent) bool {
    if (agent.subagent or agent.oracle) return false;
    if (agent.cwd.len == 0 or std.mem.eql(u8, agent.cwd, "/")) return false;
    if (agent.home) |home| {
        if (std.mem.eql(u8, agent.cwd, home)) return false;
    }
    const snapshots = agent.snapshots orelse return true;
    return !std.mem.eql(u8, snapshots, "0");
}

/// The root of the snapshot store: the git root above the working folder `cwd` (absolute, normal
/// form), else `cwd` itself. So a package folder inside a repository gets no `.ymir` of its own.
pub fn snap_root(
    gpa: std.mem.Allocator,
    os: paths.Os,
    cwd: []const u8,
    probe: paths.Probe,
) paths.Error![]u8 {
    assert(cwd.len > 0);
    return paths.project_root(gpa, os, cwd, probe);
}

/// A turn keeps at most this many files.
const TURN_FILES_MAX: u32 = Store.TAKE_FILES_MAX;
/// The first record of a turn's files blob.
const FILES_HEADER = "ymir-files 1";
const CHECKPOINT_NONE = "Files: the checkpoint has no snapshot; nothing was restored.";
const LEFT_TEXT = "Left as they are (uncertain: a background job ran while the turn changed " ++
    "them, or a change outside ymir mixed in): {s}. /ymir-undo FILE puts one back too.";

const TreeId = Store.TreeId;
const Kind = Store.Kind;
const Status = Store.Change.Status;

/// A file a turn changed: it goes back to tree `base`. Uncertain: a background job ran while a
/// batch changed it, or it changed outside ymir after the turn changed it.
pub const TurnFile = struct {
    base: TreeId,
    status: Status,
    uncertain: bool,
};

/// Whether a background job of the agent runs now. The default: none runs.
pub const Jobs = struct {
    context: ?*anyopaque = null,
    running_fn: ?*const fn (context: *anyopaque) bool = null,

    fn running(jobs: Jobs) bool {
        const running_fn = jobs.running_fn orelse return false;
        return running_fn(jobs.context.?);
    }
};

/// An undo request: no `redo` and no `files` undoes the newest turn.
pub const Request = struct {
    redo: bool = false,
    force: bool = false,
    /// Uncertain files of the turn that go back too.
    files: []const []const u8 = &.{},
};

/// The paths an undo put back and the uncertain paths it left; `text` is the report.
pub const Done = struct {
    restored: []const []const u8,
    left: []const []const u8,
    text: []const u8,
};

/// Paths that changed outside ymir after its last write; nothing was restored.
pub const Conflict = struct {
    files: []const []const u8,
    redo: bool,
};

/// What an undo did, or why it restored nothing.
pub const Outcome = union(enum) {
    done: Done,
    /// This session takes no snapshots.
    off,
    no_turn,
    no_undo,
    redo_with_files,
    /// Named files that are no uncertain file of the turn (sorted).
    not_uncertain: []const []const u8,
    changed_outside: Conflict,
    /// The store failed: the reason.
    failed: []const u8,

    /// The text of an outcome that restored nothing.
    pub fn refusal(outcome: Outcome, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return switch (outcome) {
            .done => unreachable,
            .off => "file snapshots are off in this session",
            .no_turn => "no turn to undo",
            .no_undo => "redo: no undo to undo",
            .redo_with_files => "redo takes no file names",
            .not_uncertain => |names| arena.print(
                "not an uncertain file of the last turn: {s}",
                .{try join(arena, names)},
            ),
            .changed_outside => |conflict| arena.print("Files not restored: changed outside " ++
                "ymir after its last write: {s}. {s} puts them back anyway.", .{
                try join(arena, conflict.files),
                if (conflict.redo) "/ymir-undo redo force" else "/ymir-undo force",
            }),
            .failed => |reason| arena.print("Files not restored: {s}", .{reason}),
        };
    }
};

/// A `files/history` entry: a turn's group or an undo's group.
pub const EntryKind = enum { turn, undo };

pub const EntryFile = struct {
    path: []const u8,
    status: Status,
    uncertain: bool,
};

pub const Entry = struct {
    group_ns: u64,
    kind: EntryKind,
    /// Sorted by path.
    files: []const EntryFile,
};

pub const History = union(enum) {
    off,
    /// Newest first.
    entries: []const Entry,
    /// The store failed: the reason.
    failed: []const u8,
};

/// `key`: the session id. `env`: the environment of the store's git calls; the store
/// copies it.
pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    agent: Agent,
    probe: paths.Probe,
    key: []const u8,
    env: *const std.process.Environ.Map,
) error{OutOfMemory}!Undo {
    const off: Undo = .{ .gpa = gpa, .io = io, .store = null };
    if (!snap_wanted(agent)) return off;
    if (!std.fs.path.isAbsolute(agent.cwd)) return off;
    const root = snap_root(gpa, .native, agent.cwd, probe) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        std.log.warn("file undo: no snapshot root above {s}: {t}", .{ agent.cwd, err });
        return off;
    };
    defer gpa.free(root);
    var undo = off;
    undo.store = try .init(gpa, io, root, key, env, .{});
    return undo;
}

pub fn deinit(undo: *Undo) void {
    if (undo.store) |*store| store.deinit();
    undo.clear_turn();
    undo.turn.deinit(undo.gpa);
    undo.* = undefined;
}

pub fn hooks(undo: *Undo) tools.Hooks {
    return .{ .context = undo, .vtable = &hooks_vtable };
}

/// This session takes snapshots.
pub fn on(undo: *const Undo) bool {
    return undo.store != null;
}

const hooks_vtable: tools.Hooks.VTable = .{
    .before_writes = before_writes,
    .after_writes = after_writes,
    .turn_end = turn_end,
    .idle = idle,
    .checkpoint = checkpoint,
    .rewind_files = rewind_files,
};

fn from(context: *anyopaque) *Undo {
    return @ptrCast(@alignCast(context));
}

/// Before a batch that may write: its own state (the group's `before` on the turn's first
/// one). What changed since ymir's last batch changed outside ymir: a file of the turn that
/// changed so becomes uncertain.
fn before_writes(context: *anyopaque, calls: []const tools.Call) void {
    const undo = from(context);
    if (undo.store == null) return;
    if (!snap_writes(calls)) return;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    if (undo.pre != null) return;
    var scratch: std.heap.ArenaAllocator = .init(undo.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const tree = undo.take(arena) orelse return;
    const store = &undo.store.?;
    if (undo.group_ns == null) {
        const group = undo.next_group_ns(0);
        store.pin(arena, group, .before, tree) catch |err| return undo.note_failure(err);
        undo.last_group_ns = group;
        undo.group_ns = group;
        undo.after = tree;
    } else if (undo.after) |after| {
        if (!std.mem.eql(u8, &after, &tree)) undo.mark_gap(
            arena,
            after,
            tree,
        ) catch |err| undo.note_failure(err);
    }
    undo.pre = tree;
    undo.background = undo.jobs.running();
}

/// After a writing batch: the group's `after` state, and the files the batch changed join
/// the turn's `files` blob.
fn after_writes(context: *anyopaque, calls: []const tools.Call) void {
    const undo = from(context);
    if (undo.store == null) return;
    if (!snap_writes(calls)) return;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    const group = undo.group_ns orelse return;
    const pre = undo.pre;
    undo.pre = null;
    var scratch: std.heap.ArenaAllocator = .init(undo.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const tree = undo.take(arena) orelse return;
    if (pre) |base| {
        const background = undo.background or undo.jobs.running();
        undo.add_batch(arena, group, base, tree, background) catch |err| undo.note_failure(err);
    }
    undo.known = tree;
    undo.store.?.pin(arena, group, .after, tree) catch |err| return undo.note_failure(err);
    undo.after = tree;
}

/// A checkpoint: the state now, pinned in a group of its own, is the one a rewind with
/// files goes back to. A failed snapshot leaves no checkpoint state.
fn checkpoint(context: *anyopaque) void {
    const undo = from(context);
    if (undo.store == null) return;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    undo.checkpoint_tree = null;
    var scratch: std.heap.ArenaAllocator = .init(undo.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const tree = undo.take(arena) orelse return;
    const group = undo.next_group_ns(0);
    undo.store.?.pin(arena, group, .cp, tree) catch |err| return undo.note_failure(err);
    undo.last_group_ns = group;
    undo.checkpoint_tree = tree;
    undo.known = tree;
}

/// A rewind with files: each path that ymir changed since the checkpoint goes back to its
/// state then. Unless `force`, a path that changed outside ymir since its last known state
/// stops all of it. Returns the line for the rewind's note, in `arena`.
fn rewind_files(context: *anyopaque, arena: std.mem.Allocator, force: bool) []const u8 {
    const undo = from(context);
    if (undo.store == null) return rewind.FILES_OFF;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    const base = undo.checkpoint_tree orelse return CHECKPOINT_NONE;
    const store = &undo.store.?;
    const result = store.restore(arena, base, undo.known, force) catch |err| switch (err) {
        error.OutOfMemory => return "Files not restored: out of memory",
        else => return arena.print(
            "Files not restored: {s}",
            .{store.why()},
        ) catch "Files not restored",
    };
    if (result.conflicts.len > 0) {
        const names = join(
            arena,
            result.conflicts,
        ) catch return "Files not restored: changed outside ymir after its last write";
        return arena.print(
            "Files not restored: changed outside ymir after its last write: {s}. rewind with " ++
                "force: true puts them back anyway.",
            .{names},
        ) catch "Files not restored: changed outside ymir after its last write";
    }
    if (result.restored.len == 0) return report(arena, result.restored) catch unreachable;
    // The tree after the rewind is ymir's own: the next batch sees no change outside.
    if (undo.take(arena)) |tree| {
        undo.known = tree;
        if (undo.after != null) {
            undo.after = tree;
            if (undo.group_ns) |group| store.pin(
                arena,
                group,
                .after,
                tree,
            ) catch |err| undo.note_failure(err);
        }
    }
    return report(arena, result.restored) catch "Files restored.";
}

fn turn_end(context: *anyopaque) void {
    const undo = from(context);
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    undo.group_ns = null;
    undo.pre = null;
    undo.after = null;
    undo.clear_turn();
}

/// After the turn's end went out: the store's prune, once per agent, when due. A stop (the
/// next turn's start) ends it after its current round.
fn idle(context: *anyopaque, stop: *const std.atomic.Value(bool)) void {
    const undo = from(context);
    if (undo.store == null) return;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    if (undo.pruned or undo.taken == 0) return;
    undo.pruned = true;
    var scratch: std.heap.ArenaAllocator = .init(undo.gpa);
    defer scratch.deinit();
    const store = &undo.store.?;
    _ = store.prune_due(scratch.allocator(), undo.now_ns(), stop) catch |err| std.log.warn(
        "file undo: the snapshot prune failed ({t}): {s}",
        .{ err, store.why() },
    );
}

fn clear_turn(undo: *Undo) void {
    for (undo.turn.keys()) |key| undo.gpa.free(key);
    undo.turn.clearRetainingCapacity();
}

/// The files of the turn that changed from `after` to `tree` (outside ymir) are uncertain.
fn mark_gap(undo: *Undo, arena: std.mem.Allocator, after: TreeId, tree: TreeId) Store.Error!void {
    const gap = try undo.store.?.diff(arena, after, tree);
    for (gap) |change| {
        if (undo.turn.getPtr(change.path)) |file| file.uncertain = true;
    }
}

/// The batch's files join the turn's: a new one goes back to `base`; one the turn changed
/// before keeps its base. Then the turn's files blob is pinned.
fn add_batch(
    undo: *Undo,
    arena: std.mem.Allocator,
    group: u64,
    base: TreeId,
    tree: TreeId,
    background: bool,
) Store.Error!void {
    const store = &undo.store.?;
    const batch = try store.diff(arena, base, tree);
    for (batch) |change| {
        if (undo.turn.getPtr(change.path)) |file| {
            if (background) file.uncertain = true;
            continue;
        }
        if (undo.turn.count() >= TURN_FILES_MAX) break;
        const key = try undo.gpa.dupe(u8, change.path);
        errdefer undo.gpa.free(key);
        try undo.turn.put(
            undo.gpa,
            key,
            .{ .base = base, .status = change.status, .uncertain = background },
        );
    }
    const blob = try store.blob_write(arena, try files_text(arena, &undo.turn));
    try store.pin(arena, group, .files, blob);
}

/// The work tree's state now; null: the snapshot failed (noted).
fn take(undo: *Undo, scratch: std.mem.Allocator) ?TreeId {
    const store = &undo.store.?;
    // The prune is decided at the agent's first snapshot, before it makes the store.
    const absent = undo.taken == 0 and store.presence(scratch) == .absent;
    const tree = store.take(scratch) catch |err| {
        undo.note_failure(err);
        return null;
    };
    if (absent) undo.pruned = true;
    undo.taken += 1;
    return tree;
}

fn note_failure(undo: *Undo, err: Store.Error) void {
    undo.failures += 1;
    if (undo.failure_logged) return;
    undo.failure_logged = true;
    std.log.warn(
        "file undo: a snapshot failed ({t}): {s}; undo cannot restore these files",
        .{ err, undo.store.?.why() },
    );
}

fn now_ns(undo: *const Undo) u64 {
    return std.math.cast(u64, std.Io.Timestamp.now(undo.io, .real).nanoseconds) orelse 0;
}

/// A new group's time: now, but later than this agent's newest group and than `newest_ns`.
fn next_group_ns(undo: *const Undo, newest_ns: u64) u64 {
    const floor = @max(undo.last_group_ns, newest_ns);
    const now = undo.now_ns();
    return if (now > floor) now else floor + 1;
}

// Undo and history (the runner's thread, between turns).

/// The files of the newest turn go back to their state before it; its uncertain files only
/// when named. Named right after an undo: those uncertain files of the undone turn go back
/// too. `redo`: the newest undo is undone. Nothing is restored unless the outcome is `done`.
pub fn undo_files(undo: *Undo, arena: std.mem.Allocator, request: Request) error{
    OutOfMemory,
}!Outcome {
    if (request.redo and request.files.len > 0) return .redo_with_files;
    if (undo.store == null) return .off;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    return undo.run_undo(arena, request) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .failed = try arena.dupe(u8, undo.store.?.why()) },
    };
}

fn run_undo(undo: *Undo, arena: std.mem.Allocator, request: Request) Store.Error!Outcome {
    const groups = try groups_of(arena, try undo.store.?.list(arena, .own));
    var turn_index: ?usize = null;
    var undo_index: ?usize = null;
    for (groups, 0..) |group, index| {
        if (group.refs.get(.before) != null) turn_index = index;
        if (group.refs.get(.undo_before) != null) undo_index = index;
    }
    if (request.redo) {
        const index = undo_index orelse return .no_undo;
        return undo.redo(arena, groups[index], request.force);
    }
    if (request.files.len > 0) {
        if (undo_index) |index| {
            const newer = if (turn_index) |turn| index > turn else true;
            if (newer) return undo.pick(arena, groups[index], request);
        }
    }
    const index = turn_index orelse return .no_turn;
    return undo.undo_turn(arena, groups[index], request, groups[groups.len - 1].group_ns);
}

fn undo_turn(
    undo: *Undo,
    arena: std.mem.Allocator,
    group: Group,
    request: Request,
    newest_ns: u64,
) Store.Error!Outcome {
    const store = &undo.store.?;
    const before = group.refs.get(.before).?;
    const after = group.refs.get(.after) orelse return .{
        .failed = "the state after the turn was not saved",
    };
    const files = try undo.turn_files(arena, before, after, group.refs.get(.files));
    if (try not_uncertain(arena, &files, request.files)) |names| return .{ .not_uncertain = names };
    var backs: std.ArrayList(Store.Back) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    for (files.keys(), files.values()) |path, file| {
        if (file.uncertain and !named(request.files, path)) {
            try left.append(arena, path);
            continue;
        }
        try backs.append(arena, .{ .path = path, .base = file.base, .status = file.status });
    }
    const result = try store.restore_each(arena, backs.items, after, request.force);
    if (result.conflicts.len > 0) return .{
        .changed_outside = .{ .files = result.conflicts, .redo = false },
    };
    // The undo's own group: the state before it and after it, and the turn's refs (a
    // redo makes them a turn again).
    const ns = undo.next_group_ns(newest_ns);
    undo.last_group_ns = ns;
    var then: ?TreeId = result.now;
    if (result.restored.len > 0) then = store.take(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    const pins = [_]struct { Kind, ?TreeId }{
        .{ .undo_before, result.now },
        .{ .undo_after, then },
        .{ .turn_before, before },
        .{ .turn_after, after },
        .{ .turn_files, group.refs.get(.files) },
    };
    var pin_failure: ?[]const u8 = null;
    for (pins) |pin| {
        const kind, const tree = pin;
        if (tree == null or pin_failure != null) continue;
        store.pin(arena, ns, kind, tree.?) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => pin_failure = try arena.dupe(u8, store.why()),
        };
    }
    if (then == null and pin_failure == null) pin_failure = "the state after it was not saved";
    // The next undo goes one turn further back.
    store.drop(arena, try group.snapshots(arena)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.log.warn("file undo: the undone turn's refs stay: {s}", .{store.why()}),
    };
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, try report(arena, result.restored));
    if (pin_failure) |reason| try text.print(
        arena,
        "\n/ymir-undo redo cannot undo this undo: {s}",
        .{reason},
    );
    if (left.items.len > 0) {
        std.mem.sort([]const u8, left.items, {}, path_less);
        try text.print(arena, "\n" ++ LEFT_TEXT, .{try join(arena, left.items)});
    }
    return .{ .done = .{ .restored = result.restored, .left = left.items, .text = text.items } };
}

/// Right after an undo: the named uncertain files of its turn go back too.
fn pick(undo: *Undo, arena: std.mem.Allocator, group: Group, request: Request) Store.Error!Outcome {
    const store = &undo.store.?;
    const turn_before = group.refs.get(
        .turn_before,
    ) orelse return .{ .failed = "the undone turn's state before it was not saved" };
    const turn_after = group.refs.get(
        .turn_after,
    ) orelse return .{ .failed = "the undone turn's state after it was not saved" };
    const files = try undo.turn_files(arena, turn_before, turn_after, group.refs.get(.turn_files));
    if (try not_uncertain(arena, &files, request.files)) |names| return .{ .not_uncertain = names };
    var backs: std.ArrayList(Store.Back) = .empty;
    for (request.files, 0..) |path, index| {
        // A name twice goes back once.
        if (named(request.files[0..index], path)) continue;
        const file = files.get(path).?;
        try backs.append(arena, .{ .path = path, .base = file.base, .status = file.status });
    }
    const result = try store.restore_each(arena, backs.items, turn_after, request.force);
    if (result.conflicts.len > 0) return .{
        .changed_outside = .{ .files = result.conflicts, .redo = false },
    };
    // A redo puts these files back too.
    if (store.take(arena)) |tree| {
        store.pin(arena, group.group_ns, .undo_after, tree) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.log.warn(
                "file undo: a redo will not put the picked files back: {s}",
                .{store.why()},
            ),
        };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.log.warn(
            "file undo: a redo will not put the picked files back: {s}",
            .{store.why()},
        ),
    }
    return .{ .done = .{
        .restored = result.restored,
        .left = &.{},
        .text = try report(arena, result.restored),
    } };
}

/// The newest undo undone: the files it changed take their state before it, and its turn
/// is a turn again.
fn redo(undo: *Undo, arena: std.mem.Allocator, group: Group, force: bool) Store.Error!Outcome {
    const store = &undo.store.?;
    const undo_before = group.refs.get(.undo_before).?;
    const undo_after = group.refs.get(
        .undo_after,
    ) orelse return .{ .failed = "the state after the undo was not saved" };
    const result = try store.restore(arena, undo_before, undo_after, force);
    if (result.conflicts.len > 0) return .{
        .changed_outside = .{ .files = result.conflicts, .redo = true },
    };
    const turn_kinds = [_]struct { Kind, Kind }{
        .{ .turn_before, .before },
        .{ .turn_after, .after },
        .{ .turn_files, .files },
    };
    var pin_failure: ?[]const u8 = null;
    for (turn_kinds) |pair| {
        const from_kind, const to_kind = pair;
        const tree = group.refs.get(from_kind) orelse continue;
        if (pin_failure != null) continue;
        store.pin(arena, group.group_ns, to_kind, tree) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => pin_failure = try arena.dupe(u8, store.why()),
        };
    }
    var dropped: std.ArrayList(Store.Snapshot) = .empty;
    for (try group.snapshots(arena)) |snapshot| {
        switch (snapshot.kind) {
            .before, .after, .files, .cp => {},
            .undo_before, .undo_after, .turn_before, .turn_after, .turn_files => try dropped.append(
                arena,
                snapshot,
            ),
        }
    }
    store.drop(arena, dropped.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.log.warn("file undo: the redone undo's refs stay: {s}", .{store.why()}),
    };
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "Undo undone. {s}", .{try report(arena, result.restored)});
    if (pin_failure) |reason| try text.print(
        arena,
        "\n/ymir-undo cannot undo this turn again: {s}",
        .{reason},
    );
    return .{ .done = .{ .restored = result.restored, .left = &.{}, .text = text.items } };
}

/// The groups of this session, newest first, at most `limit`: each turn with its files and
/// each undo with the files it changed and the uncertain files of its turn it left.
pub fn history(undo: *Undo, arena: std.mem.Allocator, limit: u32) error{OutOfMemory}!History {
    if (undo.store == null) return .off;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    const entries = undo.read_history(arena, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try arena.dupe(u8, undo.store.?.why()) },
    };
    return .{ .entries = entries };
}

fn read_history(undo: *Undo, arena: std.mem.Allocator, limit: u32) Store.Error![]const Entry {
    const store = &undo.store.?;
    const groups = try groups_of(arena, try store.list(arena, .own));
    var entries: std.ArrayList(Entry) = .empty;
    var index = groups.len;
    while (index > 0 and entries.items.len < limit) {
        index -= 1;
        const group = groups[index];
        var files: std.ArrayList(EntryFile) = .empty;
        if (group.refs.get(.before)) |before| {
            const turn = try undo.turn_files(
                arena,
                before,
                group.refs.get(.after) orelse before,
                group.refs.get(.files),
            );
            for (turn.keys(), turn.values()) |path, file| try files.append(
                arena,
                .{ .path = path, .status = file.status, .uncertain = file.uncertain },
            );
            std.mem.sort(EntryFile, files.items, {}, entry_file_less);
            try entries.append(
                arena,
                .{ .group_ns = group.group_ns, .kind = .turn, .files = files.items },
            );
        } else if (group.refs.get(.undo_before)) |undo_before| {
            const changes = try store.diff(
                arena,
                undo_before,
                group.refs.get(.undo_after) orelse undo_before,
            );
            for (changes) |change| try files.append(
                arena,
                .{ .path = change.path, .status = change.status, .uncertain = false },
            );
            const turn_before = group.refs.get(.turn_before);
            const turn_after = group.refs.get(.turn_after);
            if (turn_before != null and turn_after != null) {
                const turn = try undo.turn_files(arena, turn_before.?, turn_after.?, group.refs.get(
                    .turn_files,
                ));
                for (turn.keys(), turn.values()) |path, file| {
                    if (!file.uncertain or changed(changes, path)) continue;
                    try files.append(
                        arena,
                        .{ .path = path, .status = file.status, .uncertain = true },
                    );
                }
            }
            std.mem.sort(EntryFile, files.items, {}, entry_file_less);
            try entries.append(
                arena,
                .{ .group_ns = group.group_ns, .kind = .undo, .files = files.items },
            );
        }
    }
    return entries.items;
}

/// A turn's files: its files blob, or (no blob) all that differs from `before` to `after`,
/// certain.
fn turn_files(
    undo: *Undo,
    arena: std.mem.Allocator,
    before: TreeId,
    after: TreeId,
    blob: ?TreeId,
) Store.Error!FileMap {
    const store = &undo.store.?;
    if (blob) |id| {
        if (store.blob_read(arena, id)) |text| {
            if (try parse_files(arena, text)) |files| return files;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    var files: FileMap = .empty;
    for (try store.diff(arena, before, after)) |change| {
        try files.put(
            arena,
            change.path,
            .{ .base = before, .status = change.status, .uncertain = false },
        );
    }
    return files;
}

const FileMap = std.array_hash_map.String(TurnFile);

/// The refs of one group.
const Group = struct {
    group_ns: u64,
    refs: std.EnumArray(Kind, ?TreeId),

    fn snapshots(group: Group, arena: std.mem.Allocator) error{OutOfMemory}![]Store.Snapshot {
        var list: std.ArrayList(Store.Snapshot) = .empty;
        var refs = group.refs;
        var entries = refs.iterator();
        while (entries.next()) |entry| {
            const tree = entry.value.* orelse continue;
            try list.append(
                arena,
                .{ .key = "", .group_ns = group.group_ns, .kind = entry.key, .tree = tree },
            );
        }
        return list.items;
    }
};

/// The groups of `snapshots` (sorted by group), oldest first.
fn groups_of(arena: std.mem.Allocator, snapshots: []const Store.Snapshot) error{
    OutOfMemory,
}![]Group {
    var groups: std.ArrayList(Group) = .empty;
    for (snapshots) |snapshot| {
        const fresh = groups.items.len == 0 or
            groups.items[groups.items.len - 1].group_ns != snapshot.group_ns;
        if (fresh)
            try groups.append(arena, .{ .group_ns = snapshot.group_ns, .refs = .initFill(null) });
        groups.items[groups.items.len - 1].refs.set(snapshot.kind, snapshot.tree);
    }
    return groups.items;
}

/// The names that are no uncertain file of `files`, sorted; null: all are.
fn not_uncertain(
    arena: std.mem.Allocator,
    files: *const FileMap,
    names: []const []const u8,
) error{OutOfMemory}!?[]const []const u8 {
    var bad: std.ArrayList([]const u8) = .empty;
    for (names, 0..) |name, index| {
        if (named(names[0..index], name)) continue;
        const file = files.get(name);
        const uncertain = file != null and file.?.uncertain;
        if (!uncertain) try bad.append(arena, name);
    }
    if (bad.items.len == 0) return null;
    std.mem.sort([]const u8, bad.items, {}, path_less);
    return bad.items;
}

fn named(names: []const []const u8, path: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, path)) return true;
    }
    return false;
}

fn changed(changes: []const Store.Change, path: []const u8) bool {
    for (changes) |change| {
        if (std.mem.eql(u8, change.path, path)) return true;
    }
    return false;
}

/// The report of a restore.
fn report(arena: std.mem.Allocator, restored: []const []const u8) error{OutOfMemory}![]const u8 {
    if (restored.len == 0) return "Files: nothing to restore.";
    return arena.print("Files restored ({d}): {s}", .{ restored.len, try join(arena, restored) });
}

fn join(arena: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.join(arena, ", ", names);
}

fn status_byte(status: Status) u8 {
    return switch (status) {
        .added => 'A',
        .deleted => 'D',
        .modified => 'M',
    };
}

/// The files blob: the header, then `<base> <status><u|c> <path>` records, each ending in NUL,
/// sorted by path.
fn files_text(
    arena: std.mem.Allocator,
    turn: *const std.array_hash_map.String(TurnFile),
) error{OutOfMemory}![]const u8 {
    const keys = try arena.dupe([]const u8, turn.keys());
    std.mem.sort([]const u8, keys, {}, path_less);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, FILES_HEADER ++ "\x00");
    for (keys) |path| {
        const file = turn.get(path).?;
        try text.print(
            arena,
            "{s} {c}{c} {s}\x00",
            .{ &file.base, status_byte(file.status), @as(u8, if (file.uncertain)
                'u'
            else
                'c'), path },
        );
    }
    return text.items;
}

/// A files blob read back; null: not one.
fn parse_files(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?FileMap {
    var records = std.mem.splitScalar(u8, text, 0);
    const header = records.next() orelse return null;
    if (!std.mem.eql(u8, header, FILES_HEADER)) return null;
    var files: FileMap = .empty;
    while (records.next()) |record| {
        // `<base> Kf ` and at least one path byte.
        if (record.len < Store.TREE_HEX + 5) continue;
        const sep = Store.TREE_HEX;
        if (record[sep] != ' ' or record[sep + 3] != ' ') continue;
        const status: Status = switch (record[sep + 1]) {
            'A' => .added,
            'D' => .deleted,
            'M' => .modified,
            else => continue,
        };
        try files.put(
            arena,
            record[sep + 4 ..],
            .{ .base = record[0..sep].*, .status = status, .uncertain = record[sep + 2] == 'u' },
        );
    }
    return files;
}

fn path_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn entry_file_less(_: void, a: EntryFile, b: EntryFile) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

const testing = std.testing;

fn calls_of(comptime names: []const []const u8) [names.len]tools.Call {
    var calls: [names.len]tools.Call = undefined;
    for (names, &calls) |name, *call| call.* = .{ .id = "c", .name = name, .args_json = "{}" };
    return calls;
}

test "file undo: snap_writes is true for write, edit, bash and codemode" {
    inline for (.{ "write", "edit", "bash", "codemode" }) |name| {
        const calls = comptime calls_of(&.{name});
        try testing.expect(snap_writes(&calls));
    }
    // One writing call among reads is enough.
    const mixed = comptime calls_of(&.{ "read", "grep", "edit", "ls" });
    try testing.expect(snap_writes(&mixed));
}

test "file undo: snap_writes is false for reads, other tools and an empty batch" {
    const reads = comptime calls_of(&.{ "read", "grep", "find", "ls" });
    try testing.expect(!snap_writes(&reads));
    const other = comptime calls_of(&.{ "mcp__server__tool", "scout" });
    try testing.expect(!snap_writes(&other));
    try testing.expect(!snap_writes(&.{}));
}

const MAIN: Agent = .{
    .subagent = false,
    .oracle = false,
    .cwd = "/code/repo",
    .home = "/home/u",
    .snapshots = null,
};

test "file undo: snap_wanted for the main session in a project folder" {
    try testing.expect(snap_wanted(MAIN));
    var agent = MAIN;
    agent.home = null;
    try testing.expect(snap_wanted(agent));
    agent.snapshots = "1";
    try testing.expect(snap_wanted(agent));
}

test "file undo: snap_wanted is false for a subagent and an oracle" {
    var agent = MAIN;
    agent.subagent = true;
    try testing.expect(!snap_wanted(agent));
    agent = MAIN;
    agent.oracle = true;
    try testing.expect(!snap_wanted(agent));
}

test "file undo: snap_wanted is false for an empty working folder, / and $HOME" {
    var agent = MAIN;
    agent.cwd = "";
    try testing.expect(!snap_wanted(agent));
    agent.cwd = "/";
    try testing.expect(!snap_wanted(agent));
    agent.cwd = "/home/u";
    try testing.expect(!snap_wanted(agent));
}

test "file undo: snap_wanted is false with YMIR_SNAPSHOTS=0" {
    var agent = MAIN;
    agent.snapshots = "0";
    try testing.expect(!snap_wanted(agent));
}

/// A probe over a fixed list of paths.
const ListProbe = struct {
    entries: []const []const u8,

    fn probe(list: *const ListProbe) paths.Probe {
        return .{ .context = list, .exists_fn = exists };
    }

    fn exists(context: *const anyopaque, path: []const u8) bool {
        const list: *const ListProbe = @ptrCast(@alignCast(context));
        for (list.entries) |entry| {
            if (std.mem.eql(u8, entry, path)) return true;
        }
        return false;
    }
};

test "file undo: snap_root is the git root above the working folder" {
    const list: ListProbe = .{ .entries = &.{"/code/repo/.git"} };
    const nested = try snap_root(testing.allocator, .linux, "/code/repo/pkg/sub", list.probe());
    defer testing.allocator.free(nested);
    try testing.expectEqualStrings("/code/repo", nested);
    const same = try snap_root(testing.allocator, .linux, "/code/repo", list.probe());
    defer testing.allocator.free(same);
    try testing.expectEqualStrings("/code/repo", same);
}

test "file undo: snap_root is the working folder without a git root" {
    const list: ListProbe = .{ .entries = &.{"/other/.git"} };
    const root = try snap_root(testing.allocator, .linux, "/code/plain", list.probe());
    defer testing.allocator.free(root);
    try testing.expectEqualStrings("/code/plain", root);
}

/// A temporary work tree for the hooks, with the test's environment.
const UndoFixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    env: std.process.Environ.Map,
    file_system: paths.FileSystemProbe = .{ .io = testing.io },

    fn init(fixture: *UndoFixture) !void {
        const version = std.process.run(
            testing.allocator,
            testing.io,
            .{ .argv = &.{ "git", "--version" } },
        ) catch return error.SkipZigTest; // skip: missing git binary on PATH.
        testing.allocator.free(version.stdout);
        testing.allocator.free(version.stderr);
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(
            testing.io,
            ".",
            fixture.arena_state.allocator(),
        );
        // A `.git` entry makes the temporary folder the store's root, not a repository above it.
        try fixture.tmp.dir.createDir(testing.io, ".git", .default_dir);
        fixture.env = try testing.environ.createMap(testing.allocator);
        fixture.file_system = .{ .io = testing.io };
    }

    fn deinit(fixture: *UndoFixture) void {
        fixture.env.deinit();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn agent(fixture: *const UndoFixture) Agent {
        return .{
            .subagent = false,
            .oracle = false,
            .cwd = fixture.root,
            .home = null,
            .snapshots = null,
        };
    }

    fn undo(fixture: *UndoFixture, agent_value: Agent) !Undo {
        return Undo.init(
            testing.allocator,
            testing.io,
            agent_value,
            fixture.file_system.probe(),
            "s_1",
            &fixture.env,
        );
    }

    fn put(fixture: *UndoFixture, path: []const u8, data: []const u8) !void {
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn exists(fixture: *UndoFixture, path: []const u8) bool {
        fixture.tmp.dir.access(testing.io, path, .{}) catch return false;
        return true;
    }

    fn get(fixture: *UndoFixture, path: []const u8) ![]u8 {
        return fixture.tmp.dir.readFileAlloc(
            testing.io,
            path,
            fixture.arena_state.allocator(),
            .limited(1 << 16),
        );
    }

    fn arena(fixture: *UndoFixture) std.mem.Allocator {
        return fixture.arena_state.allocator();
    }
};

const EDITS = calls_of(&.{"edit"});

/// One writing batch: `writes` (path, bytes) between the hooks.
fn write_batch(fixture: *UndoFixture, undo: *Undo, writes: []const [2][]const u8) !void {
    const turn_hooks = undo.hooks();
    turn_hooks.vtable.before_writes(turn_hooks.context, &EDITS);
    for (writes) |write| try fixture.put(write[0], write[1]);
    turn_hooks.vtable.after_writes(turn_hooks.context, &EDITS);
}

fn end_turn(undo: *Undo) void {
    const turn_hooks = undo.hooks();
    turn_hooks.vtable.turn_end(turn_hooks.context);
}

fn fake_running(context: *anyopaque) bool {
    const flag: *const bool = @ptrCast(context);
    return flag.*;
}

/// a, b, c at "1". One turn: a batch changes a; a, changed outside, becomes uncertain at the
/// next batch, which changes b; c changes while a background job runs.
fn uncertain_turn(fixture: *UndoFixture, undo: *Undo, running: *bool) !void {
    try fixture.put("a.txt", "1\n");
    try fixture.put("b.txt", "1\n");
    try fixture.put("c.txt", "1\n");
    undo.jobs = .{ .context = running, .running_fn = fake_running };
    try write_batch(fixture, undo, &.{.{ "a.txt", "2\n" }});
    try fixture.put("a.txt", "outside\n");
    try write_batch(fixture, undo, &.{.{ "b.txt", "2\n" }});
    running.* = true;
    try write_batch(fixture, undo, &.{.{ "c.txt", "2\n" }});
    running.* = false;
    end_turn(undo);
}

fn expect_names(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

test "file undo: a main session's hooks take a state before and after each writing batch" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    const turn_hooks = undo.hooks();
    const reads = comptime calls_of(&.{ "read", "grep" });
    const edits = comptime calls_of(&.{"edit"});
    const shell = comptime calls_of(&.{"bash"});
    // A batch of reads takes none.
    turn_hooks.vtable.before_writes(turn_hooks.context, &reads);
    turn_hooks.vtable.after_writes(turn_hooks.context, &reads);
    try testing.expectEqual(0, undo.taken);
    try testing.expect(!f.exists(".ymir"));
    turn_hooks.vtable.before_writes(turn_hooks.context, &edits);
    try f.put("a.txt", "two\n");
    turn_hooks.vtable.after_writes(turn_hooks.context, &edits);
    turn_hooks.vtable.before_writes(turn_hooks.context, &shell);
    try f.put("b.txt", "made\n");
    turn_hooks.vtable.after_writes(turn_hooks.context, &shell);
    try testing.expectEqual(4, undo.taken);
    turn_hooks.vtable.turn_end(turn_hooks.context);
    turn_hooks.vtable.before_writes(turn_hooks.context, &edits);
    turn_hooks.vtable.after_writes(turn_hooks.context, &edits);
    turn_hooks.vtable.turn_end(turn_hooks.context);
    try testing.expectEqual(6, undo.taken);
    try testing.expectEqual(0, undo.failures);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store = &undo.store.?;
    // Each turn: before, after and the files blob.
    const snapshots = try store.list(arena, .own);
    try testing.expectEqual(6, snapshots.len);
    try testing.expectEqual(snapshots[0].group_ns, snapshots[2].group_ns);
    try testing.expectEqual(Store.Kind.files, snapshots[2].kind);
    try testing.expect(snapshots[3].group_ns > snapshots[0].group_ns);
    // The first turn's before state puts back its files: the edit and the new file.
    const result = try store.restore(arena, snapshots[0].tree, snapshots[1].tree, false);
    try testing.expectEqual(2, result.restored.len);
    try testing.expectEqualStrings(
        "one\n",
        try f.tmp.dir.readFileAlloc(testing.io, "a.txt", arena, .limited(64)),
    );
    try testing.expect(!f.exists("b.txt"));
}

test "file undo: a session start and a turn that does not write run no git" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try testing.expect(undo.on());
    const turn_hooks = undo.hooks();
    const reads = comptime calls_of(&.{ "read", "grep" });
    turn_hooks.vtable.before_writes(turn_hooks.context, &reads);
    turn_hooks.vtable.after_writes(turn_hooks.context, &reads);
    turn_hooks.vtable.turn_end(turn_hooks.context);
    const no_stop: std.atomic.Value(bool) = .init(false);
    turn_hooks.vtable.idle(turn_hooks.context, &no_stop);
    try testing.expectEqual(0, undo.taken);
    // The git environment is made at the first git call: there was none.
    try testing.expect(undo.store.?.env == null);
    try testing.expect(!undo.pruned);
    try testing.expect(!f.exists(".ymir"));
}

test "file undo: the prune runs after the turn's end, not in a turn's hooks" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    const stamp = ".ymir/local/snapshots/pruned";
    const no_stop: std.atomic.Value(bool) = .init(false);
    {
        // The agent whose first snapshot makes the store does not prune it.
        var first = try f.undo(f.agent());
        defer first.deinit();
        try write_batch(&f, &first, &.{.{ "a.txt", "0\n" }});
        end_turn(&first);
        const first_hooks = first.hooks();
        first_hooks.vtable.idle(first_hooks.context, &no_stop);
        try testing.expect(!f.exists(stamp));
    }
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try write_batch(&f, &undo, &.{.{ "a.txt", "1\n" }});
    end_turn(&undo);
    try testing.expectEqual(2, undo.taken);
    try testing.expect(!undo.pruned);
    try testing.expect(!f.exists(stamp));
    const turn_hooks = undo.hooks();
    turn_hooks.vtable.idle(turn_hooks.context, &no_stop);
    try testing.expect(undo.pruned);
    try testing.expect(f.exists(stamp));
    try testing.expectEqual(0, undo.failures);
    // Once per agent: a later turn's hooks and idle do not prune again.
    try f.tmp.dir.deleteFile(testing.io, stamp);
    try write_batch(&f, &undo, &.{.{ "a.txt", "2\n" }});
    end_turn(&undo);
    turn_hooks.vtable.idle(turn_hooks.context, &no_stop);
    try testing.expect(!f.exists(stamp));
}

test "file undo: a failed first probe leaves maintenance due" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    var empty: std.heap.FixedBufferAllocator = .init(&.{});
    try testing.expectEqual(.unknown, undo.store.?.presence(empty.allocator()));
    try testing.expectEqual(null, undo.take(empty.allocator()));
    try testing.expect(!undo.pruned);
    try testing.expectEqual(0, undo.taken);
}

test "file undo: a subagent, an oracle and YMIR_SNAPSHOTS=0 take no snapshot" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var subagent = f.agent();
    subagent.subagent = true;
    var oracle = f.agent();
    oracle.oracle = true;
    var off = f.agent();
    off.snapshots = "0";
    const edits = comptime calls_of(&.{"edit"});
    for ([_]Agent{ subagent, oracle, off }) |agent| {
        var undo = try f.undo(agent);
        defer undo.deinit();
        try testing.expect(undo.store == null);
        const turn_hooks = undo.hooks();
        turn_hooks.vtable.before_writes(turn_hooks.context, &edits);
        turn_hooks.vtable.after_writes(turn_hooks.context, &edits);
        turn_hooks.vtable.turn_end(turn_hooks.context);
        try testing.expectEqual(0, undo.taken);
        try testing.expect(!f.exists(".ymir"));
    }
}

test "file undo: a failed snapshot is logged once, counted, and the hooks go on" {
    // The one warning is expected.
    const level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = level;
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    // `.ymir` is a file: the store's folder cannot be made.
    try f.put(".ymir", "not a folder\n");
    // The warning of the failed snapshot is expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    const turn_hooks = undo.hooks();
    const edits = comptime calls_of(&.{"edit"});
    for (0..2) |_| {
        turn_hooks.vtable.before_writes(turn_hooks.context, &edits);
        turn_hooks.vtable.after_writes(turn_hooks.context, &edits);
        turn_hooks.vtable.turn_end(turn_hooks.context);
    }
    try testing.expectEqual(0, undo.taken);
    try testing.expectEqual(2, undo.failures);
    try testing.expect(undo.failure_logged);
    try testing.expect(undo.group_ns == null);
}

test "file undo: a file changed outside between batches and a file a background job may have touched are uncertain" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    var running = false;
    try uncertain_turn(&f, &undo, &running);
    const listed = try undo.history(f.arena(), 20);
    try testing.expectEqual(1, listed.entries.len);
    const entry = listed.entries[0];
    try testing.expectEqual(EntryKind.turn, entry.kind);
    try testing.expectEqual(3, entry.files.len);
    try testing.expectEqualStrings("a.txt", entry.files[0].path);
    try testing.expect(entry.files[0].uncertain);
    try testing.expectEqualStrings("b.txt", entry.files[1].path);
    try testing.expect(!entry.files[1].uncertain);
    try testing.expectEqual(Status.modified, entry.files[1].status);
    try testing.expect(entry.files[2].uncertain);
}

test "file undo: an undo puts the turn's certain files back and leaves its uncertain ones" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    var running = false;
    try uncertain_turn(&f, &undo, &running);
    const done = (try undo.undo_files(f.arena(), .{})).done;
    try expect_names(&.{"b.txt"}, done.restored);
    try expect_names(&.{ "a.txt", "c.txt" }, done.left);
    try testing.expectEqualStrings("1\n", try f.get("b.txt"));
    try testing.expectEqualStrings("outside\n", try f.get("a.txt"));
    try testing.expectEqualStrings("2\n", try f.get("c.txt"));
    try testing.expect(
        std.mem.startsWith(
            u8,
            done.text,
            "Files restored (1): b.txt\nLeft as they are (uncertain: ",
        ),
    );
    try testing.expect(
        std.mem.endsWith(u8, done.text, "): a.txt, c.txt. /ymir-undo FILE puts one back too."),
    );
}

test "file undo: a named uncertain file goes back with the turn's certain files" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    var running = false;
    try uncertain_turn(&f, &undo, &running);
    const done = (try undo.undo_files(f.arena(), .{ .files = &.{"a.txt"} })).done;
    try expect_names(&.{ "a.txt", "b.txt" }, done.restored);
    try expect_names(&.{"c.txt"}, done.left);
    try testing.expectEqualStrings("1\n", try f.get("a.txt"));
}

test "file undo: right after an undo, files alone puts that undo's uncertain files back" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    var running = false;
    try uncertain_turn(&f, &undo, &running);
    _ = (try undo.undo_files(f.arena(), .{})).done;
    const done = (try undo.undo_files(f.arena(), .{ .files = &.{"c.txt"} })).done;
    try expect_names(&.{"c.txt"}, done.restored);
    try testing.expectEqual(0, done.left.len);
    try testing.expectEqualStrings("Files restored (1): c.txt", done.text);
    try testing.expectEqualStrings("1\n", try f.get("c.txt"));
    // The undo's entry: the files it changed, and the uncertain file it still leaves.
    const entry = (try undo.history(f.arena(), 20)).entries[0];
    try testing.expectEqual(EntryKind.undo, entry.kind);
    try testing.expectEqual(3, entry.files.len);
    try testing.expectEqualStrings("a.txt", entry.files[0].path);
    try testing.expect(entry.files[0].uncertain);
    try testing.expectEqualStrings("b.txt", entry.files[1].path);
    try testing.expect(!entry.files[1].uncertain);
    try testing.expectEqualStrings("c.txt", entry.files[2].path);
    try testing.expect(!entry.files[2].uncertain);
}

test "file undo: each undo goes one turn further back" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try write_batch(&f, &undo, &.{.{ "a.txt", "2\n" }});
    end_turn(&undo);
    try write_batch(&f, &undo, &.{.{ "a.txt", "3\n" }});
    end_turn(&undo);
    _ = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
    _ = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expectEqualStrings("1\n", try f.get("a.txt"));
    try testing.expect(try undo.undo_files(f.arena(), .{}) == .no_turn);
}

test "file undo: redo undoes the last undo, and its turn can be undone again" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try write_batch(&f, &undo, &.{ .{ "a.txt", "2\n" }, .{ "new.txt", "n\n" } });
    end_turn(&undo);
    _ = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expect(!f.exists("new.txt"));
    const done = (try undo.undo_files(f.arena(), .{ .redo = true })).done;
    try expect_names(&.{ "a.txt", "new.txt" }, done.restored);
    try testing.expectEqualStrings("Undo undone. Files restored (2): a.txt, new.txt", done.text);
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
    try testing.expectEqualStrings("n\n", try f.get("new.txt"));
    try testing.expect(try undo.undo_files(f.arena(), .{ .redo = true }) == .no_undo);
    _ = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expectEqualStrings("1\n", try f.get("a.txt"));
}

test "file undo: a file changed outside after the turn stops the undo unless forced" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try f.put("b.txt", "1\n");
    try write_batch(&f, &undo, &.{ .{ "a.txt", "2\n" }, .{ "b.txt", "2\n" } });
    end_turn(&undo);
    try f.put("a.txt", "outside\n");
    const outcome = try undo.undo_files(f.arena(), .{});
    try expect_names(&.{"a.txt"}, outcome.changed_outside.files);
    try testing.expectEqualStrings("Files not restored: changed outside ymir after its last " ++
        "write: a.txt. /ymir-undo force puts them back anyway.", try outcome.refusal(f.arena()));
    try testing.expectEqualStrings("2\n", try f.get("b.txt"));
    const done = (try undo.undo_files(f.arena(), .{ .force = true })).done;
    try expect_names(&.{ "a.txt", "b.txt" }, done.restored);
    try testing.expectEqualStrings("1\n", try f.get("a.txt"));
}

fn checkpoint_now(undo: *Undo) void {
    const turn_hooks = undo.hooks();
    turn_hooks.vtable.checkpoint.?(turn_hooks.context);
}

fn rewind_now(undo: *Undo, arena: std.mem.Allocator, force: bool) []const u8 {
    const turn_hooks = undo.hooks();
    return turn_hooks.vtable.rewind_files.?(turn_hooks.context, arena, force);
}

test "file undo: a rewind with files puts back what changed since the checkpoint, not before" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try f.put("b.txt", "1\n");
    try write_batch(&f, &undo, &.{.{ "a.txt", "2\n" }});
    checkpoint_now(&undo);
    try write_batch(&f, &undo, &.{ .{ "a.txt", "3\n" }, .{ "c.txt", "new\n" } });
    try testing.expectEqualStrings(
        "Files restored (2): a.txt, c.txt",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
    try testing.expectEqualStrings("1\n", try f.get("b.txt"));
    try testing.expect(!f.exists("c.txt"));
    // The restored tree is ymir's: the next batch marks no file of the turn uncertain.
    try write_batch(&f, &undo, &.{.{ "b.txt", "2\n" }});
    for (undo.turn.values()) |file| try testing.expect(!file.uncertain);
    // Nothing changed since: a second rewind restores nothing new but b.
    end_turn(&undo);
    try testing.expectEqualStrings(
        "Files restored (1): b.txt",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings(
        "Files: nothing to restore.",
        rewind_now(&undo, f.arena(), false),
    );
}

test "file undo: a change outside since the checkpoint stops a rewind with files unless forced" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    checkpoint_now(&undo);
    try write_batch(&f, &undo, &.{.{ "a.txt", "2\n" }});
    end_turn(&undo);
    try f.put("a.txt", "outside\n");
    try testing.expectEqualStrings("Files not restored: changed outside ymir after its last " ++
        "write: a.txt. rewind with force: true puts them back anyway.", rewind_now(
        &undo,
        f.arena(),
        false,
    ));
    try testing.expectEqualStrings("outside\n", try f.get("a.txt"));
    try testing.expectEqualStrings("Files restored (1): a.txt", rewind_now(&undo, f.arena(), true));
    try testing.expectEqualStrings("1\n", try f.get("a.txt"));
}

test "file undo: a rewind with files and no checkpoint, or with snapshots off, restores nothing" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try write_batch(&f, &undo, &.{.{ "a.txt", "2\n" }});
    try testing.expectEqualStrings(CHECKPOINT_NONE, rewind_now(&undo, f.arena(), false));
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
    var off_agent = f.agent();
    off_agent.snapshots = "0";
    var off = try f.undo(off_agent);
    defer off.deinit();
    checkpoint_now(&off);
    try testing.expectEqualStrings(rewind.FILES_OFF, rewind_now(&off, f.arena(), false));
}

test "file undo: snapshots off: undo and history are off" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var off = f.agent();
    off.snapshots = "0";
    var undo = try f.undo(off);
    defer undo.deinit();
    try testing.expect(!undo.on());
    try testing.expect(try undo.undo_files(f.arena(), .{}) == .off);
    try testing.expect(try undo.history(f.arena(), 20) == .off);
}

test "file undo: no turn to undo, and redo with no undo, restore nothing" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try testing.expect(try undo.undo_files(f.arena(), .{}) == .no_turn);
    try testing.expect(try undo.undo_files(f.arena(), .{ .redo = true }) == .no_undo);
    try testing.expectEqual(0, (try undo.history(f.arena(), 20)).entries.len);
}

test "file undo: redo with files and a name that is not an uncertain file are refused" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    var running = false;
    try uncertain_turn(&f, &undo, &running);
    try testing.expect(
        try undo.undo_files(f.arena(), .{ .redo = true, .files = &.{"a.txt"} }) == .redo_with_files,
    );
    const outcome = try undo.undo_files(f.arena(), .{ .files = &.{ "zz.txt", "b.txt", "a.txt" } });
    try expect_names(&.{ "b.txt", "zz.txt" }, outcome.not_uncertain);
    try testing.expectEqualStrings(
        "not an uncertain file of the last turn: b.txt, zz.txt",
        try outcome.refusal(f.arena()),
    );
    try testing.expectEqualStrings("2\n", try f.get("b.txt"));
}

test "file undo: a store failure restores nothing and gives the reason" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try write_batch(&f, &undo, &.{.{ "a.txt", "2\n" }});
    end_turn(&undo);
    try f.tmp.dir.deleteTree(testing.io, ".ymir/local/snapshots/git/objects");
    const outcome = try undo.undo_files(f.arena(), .{});
    try testing.expect(outcome == .failed);
    try testing.expect(
        std.mem.startsWith(u8, try outcome.refusal(f.arena()), "Files not restored: git "),
    );
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
}

test "file undo: history lists the groups newest first, up to the limit, with each file's change" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try f.put("gone.txt", "g\n");
    try write_batch(&f, &undo, &.{.{ "new.txt", "n\n" }});
    end_turn(&undo);
    const turn_hooks = undo.hooks();
    turn_hooks.vtable.before_writes(turn_hooks.context, &EDITS);
    try f.put("a.txt", "2\n");
    try f.tmp.dir.deleteFile(testing.io, "gone.txt");
    turn_hooks.vtable.after_writes(turn_hooks.context, &EDITS);
    end_turn(&undo);
    try f.put("x.txt", "x\n");
    try write_batch(&f, &undo, &.{.{ "x.txt", "y\n" }});
    end_turn(&undo);
    _ = (try undo.undo_files(f.arena(), .{})).done;
    const entries = (try undo.history(f.arena(), 20)).entries;
    try testing.expectEqual(3, entries.len);
    try testing.expectEqual(EntryKind.undo, entries[0].kind);
    try testing.expectEqualStrings("x.txt", entries[0].files[0].path);
    try testing.expectEqual(EntryKind.turn, entries[1].kind);
    try testing.expect(entries[0].group_ns > entries[1].group_ns);
    try testing.expect(entries[1].group_ns > entries[2].group_ns);
    try testing.expectEqual(2, entries[1].files.len);
    try testing.expectEqual(Status.modified, entries[1].files[0].status);
    try testing.expectEqual(Status.deleted, entries[1].files[1].status);
    try testing.expectEqual(Status.added, entries[2].files[0].status);
    const limited = (try undo.history(f.arena(), 1)).entries;
    try testing.expectEqual(1, limited.len);
    try testing.expectEqual(EntryKind.undo, limited[0].kind);
}

test "file undo: the refusal texts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "file snapshots are off in this session",
        try Outcome.refusal(.off, arena),
    );
    try testing.expectEqualStrings("no turn to undo", try Outcome.refusal(.no_turn, arena));
    try testing.expectEqualStrings("redo: no undo to undo", try Outcome.refusal(.no_undo, arena));
    try testing.expectEqualStrings(
        "redo takes no file names",
        try Outcome.refusal(.redo_with_files, arena),
    );
    try testing.expectEqualStrings(
        "Files not restored: changed outside ymir after its last write: a, b. /ymir-undo redo " ++
            "force puts them back anyway.",
        try Outcome.refusal(
            .{ .changed_outside = .{ .files = &.{ "a", "b" }, .redo = true } },
            arena,
        ),
    );
    try testing.expectEqualStrings(
        "Files not restored: no tree",
        try Outcome.refusal(.{ .failed = "no tree" }, arena),
    );
}

test "file undo: outside changes between batches stay; a later outside change is uncertain" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    for ([_][]const u8{ "a.txt", "b.txt", "ext.txt", "mixed.txt", "twice.txt" }) |name|
        try f.put(name, "orig\n");
    try write_batch(&f, &undo, &.{ .{ "a.txt", "ymir\n" }, .{ "twice.txt", "ymir\n" } });
    // Between the batches, outside ymir.
    for ([_][]const u8{ "ext.txt", "gapnew.txt", "mixed.txt", "twice.txt" }) |name|
        try f.put(name, "user\n");
    try write_batch(&f, &undo, &.{ .{ "b.txt", "ymir\n" }, .{ "mixed.txt", "ymir\n" } });
    end_turn(&undo);
    const missing = try undo.undo_files(f.arena(), .{ .files = &.{"nothere.txt"} });
    try testing.expectEqualStrings(
        "not an uncertain file of the last turn: nothere.txt",
        try missing.refusal(f.arena()),
    );
    const certain = try undo.undo_files(f.arena(), .{ .files = &.{"a.txt"} });
    try testing.expectEqualStrings(
        "not an uncertain file of the last turn: a.txt",
        try certain.refusal(f.arena()),
    );
    const done = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expectEqualStrings("Files restored (3): a.txt, b.txt, mixed.txt\nLeft as they " ++
        "are (uncertain: a background job ran while the turn changed them, or a change " ++
        "outside ymir mixed in): twice.txt. /ymir-undo FILE puts one back too.", done.text);
    try testing.expectEqualStrings("orig\n", try f.get("a.txt"));
    try testing.expectEqualStrings("orig\n", try f.get("b.txt"));
    // Its state before the batch that changed it.
    try testing.expectEqualStrings("user\n", try f.get("mixed.txt"));
    try testing.expectEqualStrings("user\n", try f.get("ext.txt"));
    try testing.expectEqualStrings("user\n", try f.get("gapnew.txt"));
    try testing.expectEqualStrings("user\n", try f.get("twice.txt"));
    const by_name = (try undo.undo_files(f.arena(), .{ .files = &.{"twice.txt"} })).done;
    try testing.expectEqualStrings("Files restored (1): twice.txt", by_name.text);
    try testing.expectEqualStrings("orig\n", try f.get("twice.txt"));
}

test "file undo: redo puts back the undo with its picked file; a later outside change stops it" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("f.txt", "one\n");
    try f.put("u.txt", "one\n");
    try testing.expect(try undo.undo_files(f.arena(), .{ .redo = true }) == .no_undo);
    try write_batch(&f, &undo, &.{
        .{ "f.txt", "ymir\n" },
        .{ "u.txt", "ymir\n" },
        .{ "new.txt", "new\n" },
    });
    // u.txt changes outside after the turn changed it: the next batch marks it uncertain.
    try f.put("u.txt", "user\n");
    try write_batch(&f, &undo, &.{});
    end_turn(&undo);
    const first = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expect(
        std.mem.startsWith(u8, first.text, "Files restored (2): f.txt, new.txt\nLeft as they are"),
    );
    const picked = (try undo.undo_files(f.arena(), .{ .files = &.{"u.txt"} })).done;
    try testing.expectEqualStrings("Files restored (1): u.txt", picked.text);
    try testing.expectEqualStrings("one\n", try f.get("u.txt"));
    const redone = (try undo.undo_files(f.arena(), .{ .redo = true })).done;
    try testing.expectEqualStrings(
        "Undo undone. Files restored (3): f.txt, new.txt, u.txt",
        redone.text,
    );
    try testing.expectEqualStrings("ymir\n", try f.get("f.txt"));
    try testing.expectEqualStrings("new\n", try f.get("new.txt"));
    try testing.expectEqualStrings("user\n", try f.get("u.txt"));
    // The redone turn is the last one again.
    const again = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expect(std.mem.startsWith(u8, again.text, "Files restored (2): f.txt, new.txt"));
    try testing.expectEqualStrings("one\n", try f.get("f.txt"));
    try f.put("f.txt", "later\n");
    const stopped = try undo.undo_files(f.arena(), .{ .redo = true });
    try testing.expectEqualStrings("Files not restored: changed outside ymir after its last " ++
        "write: f.txt. /ymir-undo redo force puts them back anyway.", try stopped.refusal(
        f.arena(),
    ));
    try testing.expectEqualStrings("later\n", try f.get("f.txt"));
    _ = (try undo.undo_files(f.arena(), .{ .redo = true, .force = true })).done;
    try testing.expectEqualStrings("ymir\n", try f.get("f.txt"));
    try testing.expect(try undo.undo_files(f.arena(), .{ .redo = true }) == .no_undo);
}

test "file undo: a batch during a background job leaves its files uncertain; named they go back" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    var running = false;
    undo.jobs = .{ .context = &running, .running_fn = fake_running };
    try f.put("f.txt", "one\n");
    // A turn without a job: its file is certain.
    try write_batch(&f, &undo, &.{.{ "f.txt", "two\n" }});
    end_turn(&undo);
    running = true;
    try write_batch(&f, &undo, &.{ .{ "f.txt", "three\n" }, .{ "g.txt", "new\n" } });
    running = false;
    end_turn(&undo);
    const by_name = (try undo.undo_files(f.arena(), .{ .files = &.{"g.txt"} })).done;
    try testing.expectEqualStrings("Files restored (1): g.txt\nLeft as they are (uncertain: a " ++
        "background job ran while the turn changed them, or a change outside ymir mixed in): " ++
        "f.txt. /ymir-undo FILE puts one back too.", by_name.text);
    try testing.expect(!f.exists("g.txt"));
    try testing.expectEqualStrings("three\n", try f.get("f.txt"));
    const left = (try undo.undo_files(f.arena(), .{ .files = &.{"f.txt"} })).done;
    try testing.expectEqualStrings("Files restored (1): f.txt", left.text);
    try testing.expectEqualStrings("two\n", try f.get("f.txt"));
    // The turn before had no job: an undo puts its file back with no name.
    const before = (try undo.undo_files(f.arena(), .{})).done;
    try testing.expectEqualStrings("Files restored (1): f.txt", before.text);
    try testing.expectEqualStrings("one\n", try f.get("f.txt"));
}
