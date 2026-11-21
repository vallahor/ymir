//! When the main session takes file undo snapshots. Before the first batch of a turn that may
//! write, and after each such batch, the work tree goes into the project's snapshot store under
//! `<root>/.ymir/local/snapshots` (snapshot_store.zig). The three conditions: which batch may
//! write, which agent takes snapshots, and which folder is the root of the store. `Undo` holds
//! them on the turn loop's hooks.

const std = @import("std");
const assert = std.debug.assert;
const tools = @import("tools.zig");
const catalog = @import("../harness/catalog.zig");
const paths = @import("../platform/paths.zig");
const store_module = @import("snapshot_store.zig");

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
    /// A worker works in its own worktree.
    worker: bool,
    oracle: bool,
    /// The working folder.
    cwd: []const u8,
    /// The value of `HOME`; null: not set.
    home: ?[]const u8,
    /// The value of `YMIR_SNAPSHOTS`; null: not set.
    snapshots: ?[]const u8,
};

/// Snapshots for this agent: not a worker and not an oracle, a working folder that is not empty,
/// `/` or `$HOME`, and `YMIR_SNAPSHOTS` is not `0`.
pub fn snap_wanted(agent: Agent) bool {
    if (agent.worker or agent.oracle) return false;
    if (agent.cwd.len == 0 or std.mem.eql(u8, agent.cwd, "/")) return false;
    if (agent.home) |home| {
        if (std.mem.eql(u8, agent.cwd, home)) return false;
    }
    const snapshots = agent.snapshots orelse return true;
    return !std.mem.eql(u8, snapshots, "0");
}

/// The root of the snapshot store: the git root above the working folder `cwd` (absolute, normal
/// form), else `cwd` itself. So a package folder inside a repository gets no `.ymir` of its own.
pub fn snap_root(gpa: std.mem.Allocator, os: paths.Os, cwd: []const u8, probe: paths.Probe) paths.Error![]u8 {
    assert(cwd.len > 0);
    return paths.project_root(gpa, os, cwd, probe);
}

/// The file undo snapshots of one agent, on the turn loop's hooks: the state before the first
/// batch of a turn that may write (`before`), and after each such batch (`after`, the same ref
/// moved). A failed snapshot does not stop the turn: the first failure is logged, the next
/// ones are counted. Used on the agent's task thread only.
pub const Undo = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Null: this agent takes no snapshots.
    store: ?store_module.Store,
    /// The group of the running turn's snapshots once it wrote; null: no write yet.
    group_ns: ?u64 = null,
    /// The newest group of this agent: a new group is later, also within one clock tick.
    last_group_ns: u64 = 0,
    taken: u32 = 0,
    failures: u32 = 0,
    failure_logged: bool = false,
    /// The store's prune ran (once per agent, at its first snapshot).
    pruned: bool = false,

    /// `key`: the session id. `env`: the environment of the store's git calls.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, agent: Agent, probe: paths.Probe, key: []const u8, env: *const std.process.Environ.Map) error{OutOfMemory}!Undo {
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

    const hooks_vtable: tools.Hooks.VTable = .{ .before_writes = before_writes, .after_writes = after_writes, .turn_end = turn_end };

    fn from(context: *anyopaque) *Undo {
        return @ptrCast(@alignCast(context));
    }

    fn before_writes(context: *anyopaque, calls: []const tools.Call) void {
        const undo = from(context);
        if (undo.store == null or undo.group_ns != null) return;
        if (!snap_writes(calls)) return;
        var scratch: std.heap.ArenaAllocator = .init(undo.gpa);
        defer scratch.deinit();
        const tree = undo.take(scratch.allocator()) orelse return;
        const now = undo.now_ns();
        const group = if (now > undo.last_group_ns) now else undo.last_group_ns + 1;
        undo.store.?.pin(scratch.allocator(), group, .before, tree) catch |err| return undo.note_failure(err);
        undo.last_group_ns = group;
        undo.group_ns = group;
    }

    fn after_writes(context: *anyopaque, calls: []const tools.Call) void {
        const undo = from(context);
        const group = undo.group_ns orelse return;
        if (!snap_writes(calls)) return;
        var scratch: std.heap.ArenaAllocator = .init(undo.gpa);
        defer scratch.deinit();
        const tree = undo.take(scratch.allocator()) orelse return;
        undo.store.?.pin(scratch.allocator(), group, .after, tree) catch |err| return undo.note_failure(err);
    }

    fn turn_end(context: *anyopaque) void {
        from(context).group_ns = null;
    }

    /// The work tree's state now; null: the snapshot failed (noted).
    fn take(undo: *Undo, scratch: std.mem.Allocator) ?store_module.TreeId {
        const store = &undo.store.?;
        if (!undo.pruned) {
            undo.pruned = true;
            _ = store.prune_due(scratch, undo.now_ns()) catch |err| std.log.warn("file undo: the snapshot prune failed ({t}): {s}", .{ err, store.why() });
        }
        const tree = store.take(scratch) catch |err| {
            undo.note_failure(err);
            return null;
        };
        undo.taken += 1;
        return tree;
    }

    fn note_failure(undo: *Undo, err: store_module.Error) void {
        undo.failures += 1;
        if (undo.failure_logged) return;
        undo.failure_logged = true;
        std.log.warn("file undo: a snapshot failed ({t}): {s}; undo cannot restore these files", .{ err, undo.store.?.why() });
    }

    fn now_ns(undo: *const Undo) u64 {
        return std.math.cast(u64, std.Io.Timestamp.now(undo.io, .real).nanoseconds) orelse 0;
    }
};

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

const MAIN: Agent = .{ .worker = false, .oracle = false, .cwd = "/code/repo", .home = "/home/u", .snapshots = null };

test "file undo: snap_wanted for the main session in a project folder" {
    try testing.expect(snap_wanted(MAIN));
    var agent = MAIN;
    agent.home = null;
    try testing.expect(snap_wanted(agent));
    agent.snapshots = "1";
    try testing.expect(snap_wanted(agent));
}

test "file undo: snap_wanted is false for a worker and an oracle" {
    var agent = MAIN;
    agent.worker = true;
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
        const version = std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "git", "--version" } }) catch return error.SkipZigTest;
        testing.allocator.free(version.stdout);
        testing.allocator.free(version.stderr);
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(testing.io, ".", fixture.arena_state.allocator());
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
        return .{ .worker = false, .oracle = false, .cwd = fixture.root, .home = null, .snapshots = null };
    }

    fn undo(fixture: *UndoFixture, agent_value: Agent) !Undo {
        return Undo.init(testing.allocator, testing.io, agent_value, fixture.file_system.probe(), "s_1", &fixture.env);
    }

    fn put(fixture: *UndoFixture, path: []const u8, data: []const u8) !void {
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn exists(fixture: *UndoFixture, path: []const u8) bool {
        fixture.tmp.dir.access(testing.io, path, .{}) catch return false;
        return true;
    }
};

test "file undo: a main session's hooks take before once per turn and after per writing batch" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    const hooks = undo.hooks();
    const reads = comptime calls_of(&.{ "read", "grep" });
    const edits = comptime calls_of(&.{"edit"});
    const shell = comptime calls_of(&.{"bash"});
    // A batch of reads takes none.
    hooks.vtable.before_writes(hooks.context, &reads);
    hooks.vtable.after_writes(hooks.context, &reads);
    try testing.expectEqual(0, undo.taken);
    try testing.expect(!f.exists(".ymir"));
    hooks.vtable.before_writes(hooks.context, &edits);
    try f.put("a.txt", "two\n");
    hooks.vtable.after_writes(hooks.context, &edits);
    hooks.vtable.before_writes(hooks.context, &shell);
    try f.put("b.txt", "made\n");
    hooks.vtable.after_writes(hooks.context, &shell);
    try testing.expectEqual(3, undo.taken);
    hooks.vtable.turn_end(hooks.context);
    hooks.vtable.before_writes(hooks.context, &edits);
    hooks.vtable.after_writes(hooks.context, &edits);
    hooks.vtable.turn_end(hooks.context);
    try testing.expectEqual(5, undo.taken);
    try testing.expectEqual(0, undo.failures);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store = &undo.store.?;
    const snapshots = try store.list(arena, .own);
    try testing.expectEqual(4, snapshots.len);
    try testing.expectEqual(snapshots[0].group_ns, snapshots[1].group_ns);
    try testing.expect(snapshots[2].group_ns > snapshots[0].group_ns);
    // The first turn's before state puts back its files: the edit and the new file.
    const result = try store.restore(arena, snapshots[0].tree, snapshots[1].tree, false);
    try testing.expectEqual(2, result.restored.len);
    try testing.expectEqualStrings("one\n", try f.tmp.dir.readFileAlloc(testing.io, "a.txt", arena, .limited(64)));
    try testing.expect(!f.exists("b.txt"));
}

test "file undo: a worker, an oracle and YMIR_SNAPSHOTS=0 take no snapshot" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var worker = f.agent();
    worker.worker = true;
    var oracle = f.agent();
    oracle.oracle = true;
    var off = f.agent();
    off.snapshots = "0";
    const edits = comptime calls_of(&.{"edit"});
    for ([_]Agent{ worker, oracle, off }) |agent| {
        var undo = try f.undo(agent);
        defer undo.deinit();
        try testing.expect(undo.store == null);
        const hooks = undo.hooks();
        hooks.vtable.before_writes(hooks.context, &edits);
        hooks.vtable.after_writes(hooks.context, &edits);
        hooks.vtable.turn_end(hooks.context);
        try testing.expectEqual(0, undo.taken);
        try testing.expect(!f.exists(".ymir"));
    }
}

test "file undo: a failed snapshot is logged once, counted, and the hooks go on" {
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
    const hooks = undo.hooks();
    const edits = comptime calls_of(&.{"edit"});
    for (0..2) |_| {
        hooks.vtable.before_writes(hooks.context, &edits);
        hooks.vtable.after_writes(hooks.context, &edits);
        hooks.vtable.turn_end(hooks.context);
    }
    try testing.expectEqual(0, undo.taken);
    try testing.expectEqual(2, undo.failures);
    try testing.expect(undo.failure_logged);
    try testing.expect(undo.group_ns == null);
}
