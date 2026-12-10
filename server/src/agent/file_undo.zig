//! Checkpoint file snapshots of the main session. Snapshots are taken only on demand when
//! `checkpoint` and `rewind` with `files: true` run, never per tool call or per batch. The
//! snapshots live in the project's store under `<root>/.ymir/local/snapshots`
//! (snapshot_store.zig). `Undo` holds the store on the turn loop's hooks, takes a checkpoint
//! tree on `checkpoint`, restores changes since that tree on `rewind_files`, and prunes old
//! snapshots once on `idle` after a checkpoint snapshot runs. A failed snapshot does not stop
//! the turn: the first failure is logged, and further ones are counted.

const Undo = @This();

const std = @import("std");
const assert = std.debug.assert;
const tools = @import("tools.zig");
const paths = @import("../platform/paths.zig");
const Store = @import("snapshot_store.zig");
const rewind = @import("rewind.zig");

gpa: std.mem.Allocator,
io: std.Io,
/// Null: this agent takes no snapshots.
store: ?Store,
mutex: std.Io.Mutex = .init,
/// The newest group of this agent: a new group is later, also within one clock tick.
last_group_ns: u64 = 0,
/// The state of the last checkpoint: a rewind with files goes back to it.
checkpoint_tree: ?TreeId = null,
taken: u32 = 0,
failures: u32 = 0,
failure_logged: bool = false,
/// The store's prune ran or is not wanted (once per agent, after its first checkpoint snapshot,
/// when the turn's end went out: no turn waits for it). A store that this agent's first
/// snapshot makes is not pruned by this agent: a new store has nothing old to prune.
pruned: bool = false,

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

const CHECKPOINT_NONE = "Files: the checkpoint has no snapshot; nothing was restored.";

const TreeId = Store.TreeId;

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
    undo.* = undefined;
}

pub fn hooks(undo: *Undo) tools.Hooks {
    return .{ .context = undo, .vtable = &hooks_vtable };
}

/// This session takes checkpoint snapshots.
pub fn on(undo: *const Undo) bool {
    return undo.store != null;
}

const hooks_vtable: tools.Hooks.VTable = .{
    .before_writes = no_calls,
    .after_writes = no_calls,
    .turn_end = no_end,
    .idle = idle,
    .checkpoint = checkpoint,
    .rewind_files = rewind_files,
};

fn from(context: *anyopaque) *Undo {
    return @ptrCast(@alignCast(context));
}

fn no_calls(_: *anyopaque, _: []const tools.Call) void {}
fn no_end(_: *anyopaque) void {}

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
}

/// A rewind with files: each path that changed since the checkpoint goes back to its
/// state then. Returns the line for the rewind's note, in `arena`.
fn rewind_files(context: *anyopaque, arena: std.mem.Allocator, force: bool) []const u8 {
    const undo = from(context);
    if (undo.store == null) return rewind.FILES_OFF;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    const base = undo.checkpoint_tree orelse return CHECKPOINT_NONE;
    const store = &undo.store.?;
    const result = store.restore(arena, base, null, force) catch |err| switch (err) {
        error.OutOfMemory => return "Files not restored: out of memory",
        else => return arena.print(
            "Files not restored: {s}",
            .{store.why()},
        ) catch "Files not restored",
    };
    return report(arena, result.restored) catch "Files restored.";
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

/// The report of a restore.
fn report(arena: std.mem.Allocator, restored: []const []const u8) error{OutOfMemory}![]const u8 {
    if (restored.len == 0) return "Files: nothing to restore.";
    return arena.print(
        "Files restored ({d}): {s}",
        .{ restored.len, try std.mem.join(arena, ", ", restored) },
    );
}

const testing = std.testing;

fn calls_of(comptime names: []const []const u8) [names.len]tools.Call {
    var calls: [names.len]tools.Call = undefined;
    for (names, &calls) |name, *call| call.* = .{ .id = "c", .name = name, .args_json = "{}" };
    return calls;
}

const MAIN: Agent = .{
    .subagent = false,
    .oracle = false,
    .cwd = "/code/project",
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

fn checkpoint_now(undo: *Undo) void {
    const turn_hooks = undo.hooks();
    turn_hooks.vtable.checkpoint.?(turn_hooks.context);
}

fn rewind_now(undo: *Undo, arena: std.mem.Allocator, force: bool) []const u8 {
    const turn_hooks = undo.hooks();
    return turn_hooks.vtable.rewind_files.?(turn_hooks.context, arena, force);
}

test "file undo: writing batches and codemode skip snapshots; checkpoint and rewind restore" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "1\n");
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    const turn_hooks = undo.hooks();
    inline for (.{ "codemode", "edit", "write", "bash" }) |name| {
        const calls = comptime calls_of(&.{name});
        turn_hooks.vtable.before_writes(turn_hooks.context, &calls);
        turn_hooks.vtable.after_writes(turn_hooks.context, &calls);
    }
    turn_hooks.vtable.turn_end(turn_hooks.context);
    try testing.expectEqual(@as(u32, 0), undo.taken);
    try testing.expect(!f.exists(".ymir"));
    checkpoint_now(&undo);
    try testing.expectEqual(@as(u32, 1), undo.taken);
    try f.put("a.txt", "2\n");
    try f.put("b.txt", "new\n");
    try testing.expectEqualStrings(
        "Files restored (2): a.txt, b.txt",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings("1\n", try f.get("a.txt"));
    try testing.expect(!f.exists("b.txt"));
}

test "file undo: a session start and a turn without checkpoint run no git" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try testing.expect(undo.store != null);
    const turn_hooks = undo.hooks();
    const reads = comptime calls_of(&.{ "read", "grep", "codemode" });
    turn_hooks.vtable.before_writes(turn_hooks.context, &reads);
    turn_hooks.vtable.after_writes(turn_hooks.context, &reads);
    turn_hooks.vtable.turn_end(turn_hooks.context);
    const no_stop: std.atomic.Value(bool) = .init(false);
    turn_hooks.vtable.idle(turn_hooks.context, &no_stop);
    try testing.expectEqual(@as(u32, 0), undo.taken);
    try testing.expect(!f.exists(".ymir"));
}

test "file undo: the prune runs on idle after a checkpoint snapshot, once per agent" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    const stamp = ".ymir/local/snapshots/pruned";
    const no_stop: std.atomic.Value(bool) = .init(false);
    // An agent whose first checkpoint makes the store does not prune it.
    {
        var first = try f.undo(f.agent());
        defer first.deinit();
        checkpoint_now(&first);
        try testing.expect(first.pruned);
        const first_hooks = first.hooks();
        first_hooks.vtable.idle(first_hooks.context, &no_stop);
        try testing.expect(!f.exists(stamp));
    }
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    checkpoint_now(&undo);
    try testing.expectEqual(@as(u32, 1), undo.taken);
    try testing.expect(!undo.pruned);
    try testing.expect(!f.exists(stamp));
    const turn_hooks = undo.hooks();
    turn_hooks.vtable.idle(turn_hooks.context, &no_stop);
    try testing.expect(undo.pruned);
    try testing.expect(f.exists(stamp));
    try testing.expectEqual(@as(u32, 0), undo.failures);
    // Once per agent: a later checkpoint and idle do not prune again.
    try f.tmp.dir.deleteFile(testing.io, stamp);
    checkpoint_now(&undo);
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
    try testing.expectEqual(@as(u32, 0), undo.taken);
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
    for ([_]Agent{ subagent, oracle, off }) |agent| {
        var undo = try f.undo(agent);
        defer undo.deinit();
        try testing.expect(undo.store == null);
        try testing.expect(!undo.on());
        checkpoint_now(&undo);
        try testing.expectEqual(@as(u32, 0), undo.taken);
        try testing.expect(!f.exists(".ymir"));
    }
}

test "file undo: a failed checkpoint snapshot is logged once, counted, and leaves no checkpoint" {
    const level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = level;
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    // `.ymir` is a file: the store's folder cannot be made.
    try f.put(".ymir", "not a folder\n");
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    checkpoint_now(&undo);
    checkpoint_now(&undo);
    try testing.expectEqual(@as(u32, 0), undo.taken);
    try testing.expectEqual(@as(u32, 2), undo.failures);
    try testing.expect(undo.failure_logged);
    try testing.expect(undo.checkpoint_tree == null);
}

test "file undo: a rewind with files puts back what changed since the checkpoint, not before" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "1\n");
    try f.put("b.txt", "1\n");
    try f.put("a.txt", "2\n");
    checkpoint_now(&undo);
    try f.put("a.txt", "3\n");
    try f.put("c.txt", "new\n");
    try testing.expectEqualStrings(
        "Files restored (2): a.txt, c.txt",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
    try testing.expectEqualStrings("1\n", try f.get("b.txt"));
    try testing.expect(!f.exists("c.txt"));
    // A second rewind restores new changes since the checkpoint, then nothing when clean.
    try f.put("b.txt", "2\n");
    try testing.expectEqualStrings(
        "Files restored (1): b.txt",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings(
        "Files: nothing to restore.",
        rewind_now(&undo, f.arena(), false),
    );
}

test "file undo: a rewind with files and no checkpoint, or with snapshots off, restores nothing" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "2\n");
    try testing.expectEqualStrings(CHECKPOINT_NONE, rewind_now(&undo, f.arena(), false));
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
    var off_agent = f.agent();
    off_agent.snapshots = "0";
    var off = try f.undo(off_agent);
    defer off.deinit();
    checkpoint_now(&off);
    try testing.expectEqualStrings(rewind.FILES_OFF, rewind_now(&off, f.arena(), false));
}
