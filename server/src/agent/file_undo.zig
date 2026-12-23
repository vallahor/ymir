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
const harness_files = @import("../harness/files.zig");
const Store = @import("snapshot_store.zig");
const rewind = @import("rewind.zig");

pub const ContentHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;
const HASH_CHUNK_BYTES: usize = 16 * 1024;

gpa: std.mem.Allocator,
io: std.Io,
/// Null: this agent takes no snapshots.
store: ?Store,
mutex: std.Io.Mutex = .init,
/// The newest group of this agent: a new group is later, also within one clock tick.
last_group_ns: u64 = 0,
/// The state of the last checkpoint: a rewind with files goes back to it.
checkpoint_tree: ?TreeId = null,
/// The files that the last checkpoint left out by size (paths owned by `gpa`): their content then
/// is in no snapshot, so a rewind leaves them as they are.
checkpoint_left: Store.LeftOut = .empty,
/// Content hashes of files ymir itself wrote since the last checkpoint, keyed by store-root-
/// relative path (`/` separators, owned by `gpa`). Cleared on each checkpoint; restored paths
/// leave on rewind. Empty when no checkpoint is active.
written: std.hash_map.String(ContentHash) = .empty,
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
    undo.clear_written();
    undo.written.deinit(undo.gpa);
    undo.clear_left();
    undo.checkpoint_left.deinit(undo.gpa);
    if (undo.store) |*store| store.deinit();
    undo.* = undefined;
}

pub fn hooks(undo: *Undo) tools.Hooks {
    return .{ .context = undo, .vtable = &hooks_vtable };
}

pub fn write_observer(undo: *Undo) harness_files.WriteObserver {
    return .{ .context = undo, .record_fn = observe_write, .record_file_fn = observe_file };
}

/// Records the content hash of a file ymir itself wrote, scoped to the active checkpoint.
/// No-op when snapshots are off, no checkpoint is active, or `full_path` is outside the store
/// root. Computes SHA-256 in memory with no git work.
pub fn record_write(undo: *Undo, full_path: []const u8, content: []const u8) void {
    undo.record(full_path, content);
}

/// `content` null: the file on the disk has it. A file over the hash limit has no entry, so a
/// rewind without force leaves it.
fn record(undo: *Undo, full_path: []const u8, content: ?[]const u8) void {
    if (undo.store == null) return;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    if (undo.checkpoint_tree == null) return;
    const store = &undo.store.?;
    const rel = (relative_to_root(undo.gpa, store.root, full_path) catch return) orelse return;
    const digest = if (content) |bytes| hash_bytes(bytes) else blk: {
        const on_disk = hash_disk_file(undo.io, undo.gpa, store.root, rel) catch null;
        break :blk on_disk orelse {
            undo.remove_written(rel);
            undo.gpa.free(rel);
            return;
        };
    };
    const entry = undo.written.getOrPut(undo.gpa, rel) catch {
        undo.gpa.free(rel);
        return;
    };
    if (entry.found_existing) {
        undo.gpa.free(rel);
    } else {
        entry.key_ptr.* = rel;
    }
    entry.value_ptr.* = digest;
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

fn observe_write(context: *anyopaque, full_path: []const u8, content: []const u8) void {
    from(context).record_write(full_path, content);
}

fn observe_file(context: *anyopaque, full_path: []const u8) void {
    from(context).record(full_path, null);
}

fn no_calls(_: *anyopaque, _: []const tools.Call) void {}
fn no_end(_: *anyopaque) void {}

fn clear_written(undo: *Undo) void {
    var keys = undo.written.keyIterator();
    while (keys.next()) |key| undo.gpa.free(key.*);
    undo.written.clearRetainingCapacity();
}

fn clear_left(undo: *Undo) void {
    var keys = undo.checkpoint_left.keyIterator();
    while (keys.next()) |key| undo.gpa.free(key.*);
    undo.checkpoint_left.clearRetainingCapacity();
}

fn keep_left(undo: *Undo, left: *const Store.LeftOut) error{OutOfMemory}!void {
    assert(undo.checkpoint_left.count() == 0);
    try undo.checkpoint_left.ensureTotalCapacity(undo.gpa, left.count());
    var entries = left.iterator();
    while (entries.next()) |entry| undo.checkpoint_left.putAssumeCapacity(
        try undo.gpa.dupe(u8, entry.key_ptr.*),
        entry.value_ptr.*,
    );
}

fn remove_written(undo: *Undo, rel_path: []const u8) void {
    if (undo.written.fetchRemove(rel_path)) |entry| undo.gpa.free(entry.key);
}

/// A checkpoint: the state now, pinned in a group of its own, is the one a rewind with
/// files goes back to. A failed snapshot leaves no checkpoint state.
fn checkpoint(context: *anyopaque) void {
    const undo = from(context);
    if (undo.store == null) return;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    undo.checkpoint_tree = null;
    undo.clear_written();
    undo.clear_left();
    var scratch: std.heap.ArenaAllocator = .init(undo.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var left: Store.LeftOut = .empty;
    const tree = undo.take(arena, &left) orelse return;
    undo.keep_left(&left) catch |err| return undo.note_failure(err);
    const group = undo.next_group_ns(0);
    undo.store.?.pin(arena, group, .cp, tree) catch |err| return undo.note_failure(err);
    undo.last_group_ns = group;
    undo.checkpoint_tree = tree;
}

/// A rewind with files: each path that changed since the checkpoint goes back to its
/// state then. Unless `force`, a changed path whose current hash differs from the last hash
/// ymir recorded (or that ymir never wrote since the checkpoint) is refused and left intact.
/// A file that the checkpoint left out by size is never removed or written, also with `force`.
/// Returns the line for the rewind's note, in `arena`.
fn rewind_files(context: *anyopaque, arena: std.mem.Allocator, force: bool) []const u8 {
    const undo = from(context);
    if (undo.store == null) return rewind.FILES_OFF;
    undo.mutex.lockUncancelable(undo.io);
    defer undo.mutex.unlock(undo.io);
    const base = undo.checkpoint_tree orelse return CHECKPOINT_NONE;
    const store = &undo.store.?;
    var left: Store.LeftOut = .empty;
    const now = store.take_noting(arena, &left) catch |err| switch (err) {
        error.OutOfMemory => return "Files not restored: out of memory",
        else => return arena.print(
            "Files not restored: {s}",
            .{store.why()},
        ) catch "Files not restored",
    };
    const changes = store.diff(arena, base, now) catch |err| switch (err) {
        error.OutOfMemory => return "Files not restored: out of memory",
        else => return arena.print(
            "Files not restored: {s}",
            .{store.why()},
        ) catch "Files not restored",
    };
    const unsaved = undo.unsaved_of(arena, changes, &left) catch
        return "Files not restored: out of memory";
    var safe_backs: std.ArrayList(Store.Back) = .empty;
    var refused: std.ArrayList([]const u8) = .empty;
    for (changes) |change| {
        // The checkpoint's tree does not have it, but it was there: not a file made since.
        if (undo.checkpoint_left.contains(change.path)) continue;
        const safe = force or blk: {
            const expected = undo.written.get(change.path) orelse break :blk false;
            const current = (hash_disk_file(
                undo.io,
                arena,
                store.root,
                change.path,
            ) catch return "Files not restored: out of memory") orelse break :blk false;
            break :blk std.mem.eql(u8, &expected, &current);
        };
        if (safe) {
            safe_backs.append(arena, .{
                .path = change.path,
                .base = base,
                .status = change.status,
            }) catch return "Files not restored: out of memory";
        } else {
            refused.append(arena, change.path) catch return "Files not restored: out of memory";
        }
    }
    std.mem.sort([]const u8, refused.items, {}, path_less);
    var restored: []const []const u8 = &.{};
    if (safe_backs.items.len > 0) {
        const result = store.restore_backs(arena, safe_backs.items, now) catch |err| switch (err) {
            error.OutOfMemory => return "Files not restored: out of memory",
            else => return arena.print(
                "Files not restored: {s}",
                .{store.why()},
            ) catch "Files not restored",
        };
        restored = result.restored;
        for (restored) |path| undo.remove_written(path);
    }
    if (force) undo.clear_written();
    return report(arena, restored, refused.items, unsaved) catch if (refused.items.len > 0)
        "Files not restored (changed outside ymir); rewind with force=true overrides."
    else
        "Files restored.";
}

/// The paths that a rewind cannot put back, sorted: a file that the checkpoint or the take now
/// left out by size, and that is not the same file as at the checkpoint. A path of `changes` that
/// the checkpoint's tree has is not one of them.
fn unsaved_of(
    undo: *const Undo,
    arena: std.mem.Allocator,
    changes: []const Store.Change,
    left: *const Store.LeftOut,
) error{OutOfMemory}![]const []const u8 {
    var unsaved: std.ArrayList([]const u8) = .empty;
    var before = undo.checkpoint_left.iterator();
    while (before.next()) |entry| {
        const full = try std.fs.path.join(arena, &.{ undo.store.?.root, entry.key_ptr.* });
        const stat = std.Io.Dir.cwd().statFile(undo.io, full, .{ .follow_symlinks = false }) catch
            null;
        const same = if (stat) |s| std.meta.eql(entry.value_ptr.*, Store.Stamp.of(s)) else false;
        if (!same) try unsaved.append(arena, try arena.dupe(u8, entry.key_ptr.*));
    }
    var saved: std.hash_map.String(void) = .empty;
    for (changes) |change| try saved.put(arena, change.path, {});
    var after = left.keyIterator();
    while (after.next()) |path| {
        if (undo.checkpoint_left.contains(path.*) or saved.contains(path.*)) continue;
        try unsaved.append(arena, path.*);
    }
    std.mem.sort([]const u8, unsaved.items, {}, path_less);
    return unsaved.items;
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

/// The work tree's state now, and the files it leaves out by size in `left`; null: the snapshot
/// failed (noted).
fn take(undo: *Undo, scratch: std.mem.Allocator, left: *Store.LeftOut) ?TreeId {
    const store = &undo.store.?;
    // The prune is decided at the agent's first snapshot, before it makes the store.
    const absent = undo.taken == 0 and store.presence(scratch) == .absent;
    const tree = store.take_noting(scratch, left) catch |err| {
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

fn hash_bytes(bytes: []const u8) ContentHash {
    var out: ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

/// Hashes the regular file at `<root>/<rel_path>` without following a symlink leaf.
/// Returns null when the file is missing, unreadable, a symlink, not regular, or too large.
fn hash_disk_file(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    rel_path: []const u8,
) error{OutOfMemory}!?ContentHash {
    const full = try std.fs.path.join(arena, &.{ root, rel_path });
    defer arena.free(full);
    const file = std.Io.Dir.cwd().openFile(io, full, .{
        .mode = .read_only,
        .follow_symlinks = false,
    }) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file or stat.size > harness_files.FILE_BYTES_MAX) return null;
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    var reader_buffer: [HASH_CHUNK_BYTES]u8 = undefined;
    var reader = file.readerStreaming(io, &reader_buffer);
    var chunk: [HASH_CHUNK_BYTES]u8 = undefined;
    var total: u64 = 0;
    const chunks_max = harness_files.FILE_BYTES_MAX / HASH_CHUNK_BYTES + 1;
    for (0..chunks_max) |_| {
        const count = reader.interface.readSliceShort(&chunk) catch return null;
        if (count == 0) return hasher.finalResult();
        total += count;
        if (total > harness_files.FILE_BYTES_MAX) return null;
        hasher.update(chunk[0..count]);
    }
    return null;
}

/// Relativizes an absolute normal-form `full_path` under `root` to git's `/` form; null
/// when `full_path` is not strictly inside `root`.
fn relative_to_root(
    gpa: std.mem.Allocator,
    root: []const u8,
    full_path: []const u8,
) error{OutOfMemory}!?[]u8 {
    if (!paths.is_inside(.native, full_path, root)) return null;
    if (full_path.len <= root.len) return null;
    var start = root.len;
    if (root.len > 0 and !std.fs.path.isSep(root[root.len - 1])) {
        if (!std.fs.path.isSep(full_path[start])) return null;
        start += 1;
    }
    while (start < full_path.len and std.fs.path.isSep(full_path[start])) : (start += 1) {}
    if (start >= full_path.len) return null;
    const rel = try gpa.dupe(u8, full_path[start..]);
    for (rel) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return rel;
}

fn path_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The report of a restore. `unsaved`: the files whose state at the checkpoint is in no snapshot.
fn report(
    arena: std.mem.Allocator,
    restored: []const []const u8,
    refused: []const []const u8,
    unsaved: []const []const u8,
) error{OutOfMemory}![]const u8 {
    const done = try report_restored(arena, restored, refused);
    if (unsaved.len == 0) return done;
    return arena.print(
        "{s}{s} Not in the snapshot (text over {d} MiB or binary over {d} KiB), left as is: {s}.",
        .{
            done,
            if (std.mem.endsWith(u8, done, ".")) "" else ".",
            Store.TEXT_BYTES_MAX >> 20,
            Store.BINARY_BYTES_MAX >> 10,
            try std.mem.join(arena, ", ", unsaved),
        },
    );
}

fn report_restored(
    arena: std.mem.Allocator,
    restored: []const []const u8,
    refused: []const []const u8,
) error{OutOfMemory}![]const u8 {
    if (restored.len == 0 and refused.len == 0) return "Files: nothing to restore.";
    if (refused.len == 0) {
        return arena.print(
            "Files restored ({d}): {s}",
            .{ restored.len, try std.mem.join(arena, ", ", restored) },
        );
    }
    const refused_names = try std.mem.join(arena, ", ", refused);
    if (restored.len == 0) {
        return arena.print(
            "Files not restored (changed outside ymir): {s}. rewind with force=true overrides.",
            .{refused_names},
        );
    }
    return arena.print(
        "Files restored ({d}): {s}. Refused (changed outside ymir): {s}. " ++
            "rewind with force=true overrides.",
        .{ restored.len, try std.mem.join(arena, ", ", restored), refused_names },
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
    const ctx: harness_files.Context = .{
        .io = testing.io,
        .root = f.root,
        .write_observer = undo.write_observer(),
    };
    const edit_a = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"a.txt\",\"old\":\"1\\n\",\"new\":\"2\\n\"}",
    );
    try testing.expect(!(try harness_files.edit(f.arena(), &ctx, edit_a, false)).failed);
    try testing.expect(!(try harness_files.write(
        f.arena(),
        &ctx,
        harness_files.Args.parse(f.arena(), "{\"path\":\"b.txt\",\"content\":\"new\\n\"}"),
        false,
    )).failed);
    // Recording write hashes takes no extra snapshots.
    try testing.expectEqual(@as(u32, 1), undo.taken);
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
    var left: Store.LeftOut = .empty;
    try testing.expectEqual(null, undo.take(empty.allocator(), &left));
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
    const ctx: harness_files.Context = .{
        .io = testing.io,
        .root = f.root,
        .write_observer = undo.write_observer(),
    };
    try f.put("a.txt", "1\n");
    try f.put("b.txt", "1\n");
    try f.put("a.txt", "2\n");
    checkpoint_now(&undo);
    const edit_args = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"a.txt\",\"old\":\"2\\n\",\"new\":\"3\\n\"}",
    );
    const edited = try harness_files.edit(f.arena(), &ctx, edit_args, false);
    try testing.expect(!edited.failed);
    const write_args = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"c.txt\",\"content\":\"new\\n\"}",
    );
    const created = try harness_files.write(f.arena(), &ctx, write_args, false);
    try testing.expect(!created.failed);
    try testing.expectEqualStrings(
        "Files restored (2): a.txt, c.txt",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings("2\n", try f.get("a.txt"));
    try testing.expectEqualStrings("1\n", try f.get("b.txt"));
    try testing.expect(!f.exists("c.txt"));
    // A second rewind restores new ymir changes since the checkpoint, then nothing when clean.
    const edit_b = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"b.txt\",\"old\":\"1\\n\",\"new\":\"2\\n\"}",
    );
    const edited_b = try harness_files.edit(f.arena(), &ctx, edit_b, false);
    try testing.expect(!edited_b.failed);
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

test "file undo: outside edit after checkpoint is refused unless force=true" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    try f.put("a.txt", "before\n");
    checkpoint_now(&undo);
    // Edit made outside ymir after the checkpoint (not recorded by edit/write).
    try f.put("a.txt", "outside edit\n");
    const refused = rewind_now(&undo, f.arena(), false);
    try testing.expect(std.mem.find(u8, refused, "a.txt") != null);
    try testing.expect(std.mem.find(u8, refused, "force=true") != null);
    try testing.expectEqualStrings("outside edit\n", try f.get("a.txt"));
    const forced = rewind_now(&undo, f.arena(), true);
    try testing.expectEqualStrings("Files restored (1): a.txt", forced);
    try testing.expectEqualStrings("before\n", try f.get("a.txt"));
}

test "file undo: a rewrite of a huge file goes back at a rewind" {
    const huge_edit = @import("../codemode/huge_edit.zig");
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    const ctx: harness_files.Context = .{
        .io = testing.io,
        .root = f.root,
        .write_observer = undo.write_observer(),
    };
    try f.put("big.log", "one\ntwo\n");
    checkpoint_now(&undo);
    const request: huge_edit.Request = .{
        .steps = &.{.{ .find = "one", .with = "1" }},
        .source = .of(try f.tmp.dir.statFile(testing.io, "big.log", .{})),
        .counts = &.{1},
        .out_bytes = 6,
    };
    const text = try std.json.Stringify.valueAlloc(f.arena(), request, .{});
    const stop: std.atomic.Value(bool) = .init(false);
    const result = try harness_files.rewrite(
        f.arena(),
        &ctx,
        harness_files.Args.parse(f.arena(), "{\"path\":\"big.log\"}"),
        try std.json.parseFromSliceLeaky(std.json.Value, f.arena(), text, .{}),
        &stop,
    );
    try testing.expect(!result.failed);
    try testing.expectEqualStrings("1\ntwo\n", try f.get("big.log"));
    try testing.expectEqualStrings(
        "Files restored (1): big.log",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings("one\ntwo\n", try f.get("big.log"));
}

test "file undo: a rewind never removes a file that the checkpoint left out by size" {
    const text = try testing.allocator.alloc(u8, Store.TEXT_BYTES_MAX + 64);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    const unsaved = " Not in the snapshot (text over 2 MiB or binary over 256 KiB), left as is: ";
    for ([_]bool{ false, true }) |force| {
        var f: UndoFixture = undefined;
        try f.init();
        defer f.deinit();
        try f.put("a.txt", "1\n");
        try f.put("same.log", text);
        try f.put("shrunk.log", text);
        try f.put("still.log", text);
        try f.put("gone.log", text);
        try f.put("grown.log", "small\n");
        var undo = try f.undo(f.agent());
        defer undo.deinit();
        checkpoint_now(&undo);
        try testing.expectEqualStrings(
            "Files: nothing to restore.",
            rewind_now(&undo, f.arena(), force),
        );
        const observer = undo.write_observer();
        const writes = [_]struct { path: []const u8, data: []const u8 }{
            .{ .path = "a.txt", .data = "2\n" },
            .{ .path = "shrunk.log", .data = "short\n" },
            .{ .path = "still.log", .data = text[1..] },
            .{ .path = "grown.log", .data = text },
            .{ .path = "made.log", .data = text },
        };
        for (writes) |write| {
            try f.put(write.path, write.data);
            const full = try std.fs.path.join(f.arena(), &.{ f.root, write.path });
            observer.record_file_fn.?(observer.context, full);
        }
        try f.tmp.dir.deleteFile(testing.io, "gone.log");
        try testing.expectEqualStrings(
            try f.arena().print(
                "Files restored (2): a.txt, grown.log.{s}" ++
                    "gone.log, made.log, shrunk.log, still.log.",
                .{unsaved},
            ),
            rewind_now(&undo, f.arena(), force),
        );
        try testing.expectEqualStrings("1\n", try f.get("a.txt"));
        try testing.expectEqualStrings("small\n", try f.get("grown.log"));
        try testing.expectEqualStrings("short\n", try f.get("shrunk.log"));
        for ([_][]const u8{ "same.log", "still.log", "made.log" }) |path| {
            try testing.expect(f.exists(path));
        }
        try testing.expect(!f.exists("gone.log"));
    }
}

test "file undo: force=false restores ymir edits while refusing outside edits and post-ymir edits" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    var undo = try f.undo(f.agent());
    defer undo.deinit();
    const ctx: harness_files.Context = .{
        .io = testing.io,
        .root = f.root,
        .write_observer = undo.write_observer(),
    };
    try f.put("ymir.txt", "base-ymir\n");
    try f.put("both.txt", "base-both\n");
    try f.put("user.txt", "base-user\n");
    // Writes before a checkpoint record nothing and take no snapshots.
    const pre_args = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"ymir.txt\",\"content\":\"base-ymir\\n\"}",
    );
    try testing.expect(!(try harness_files.write(f.arena(), &ctx, pre_args, false)).failed);
    try testing.expectEqual(@as(usize, 0), undo.written.count());
    try testing.expectEqual(@as(u32, 0), undo.taken);

    checkpoint_now(&undo);
    // Only ymir edits ymir.txt.
    const edit_ymir = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"ymir.txt\",\"old\":\"base-ymir\\n\",\"new\":\"ymir-only\\n\"}",
    );
    try testing.expect(!(try harness_files.edit(f.arena(), &ctx, edit_ymir, false)).failed);
    // Ymir edits both.txt, then an outside edit modifies it further.
    const edit_both = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"both.txt\",\"old\":\"base-both\\n\",\"new\":\"ymir-step\\n\"}",
    );
    try testing.expect(!(try harness_files.edit(f.arena(), &ctx, edit_both, false)).failed);
    try f.put("both.txt", "outside-after-ymir\n");
    // Outside edits user.txt without ymir ever writing it.
    try f.put("user.txt", "outside-only\n");

    const mixed = rewind_now(&undo, f.arena(), false);
    try testing.expectEqualStrings(
        "Files restored (1): ymir.txt. Refused (changed outside ymir): both.txt, user.txt. " ++
            "rewind with force=true overrides.",
        mixed,
    );
    // ymir.txt went back; outside edits stay intact.
    try testing.expectEqualStrings("base-ymir\n", try f.get("ymir.txt"));
    try testing.expectEqualStrings("outside-after-ymir\n", try f.get("both.txt"));
    try testing.expectEqualStrings("outside-only\n", try f.get("user.txt"));

    // force=true overrides and puts the remaining outside edits back.
    const forced = rewind_now(&undo, f.arena(), true);
    try testing.expectEqualStrings("Files restored (2): both.txt, user.txt", forced);
    try testing.expectEqualStrings("base-both\n", try f.get("both.txt"));
    try testing.expectEqualStrings("base-user\n", try f.get("user.txt"));
}

test "file undo: new checkpoint clears recorded writes; subdir matches root" {
    var f: UndoFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "pkg/sub");
    try f.put("pkg/sub/a.txt", "v1\n");
    const sub_root = try std.fs.path.join(f.arena(), &.{ f.root, "pkg", "sub" });
    var sub_agent = f.agent();
    sub_agent.cwd = sub_root;
    var undo = try f.undo(sub_agent);
    defer undo.deinit();
    const ctx: harness_files.Context = .{
        .io = testing.io,
        .root = sub_root,
        .write_observer = undo.write_observer(),
    };
    checkpoint_now(&undo);
    const edit_sub = harness_files.Args.parse(
        f.arena(),
        "{\"path\":\"a.txt\",\"old\":\"v1\\n\",\"new\":\"v2\\n\"}",
    );
    try testing.expect(!(try harness_files.edit(f.arena(), &ctx, edit_sub, false)).failed);
    // A second checkpoint clears the write hashes recorded for the first checkpoint.
    checkpoint_now(&undo);
    try testing.expectEqual(@as(usize, 0), undo.written.count());
    try f.put("pkg/sub/a.txt", "outside-after-cp2\n");
    const refused = rewind_now(&undo, f.arena(), false);
    try testing.expect(std.mem.find(u8, refused, "pkg/sub/a.txt") != null);
    try testing.expect(std.mem.find(u8, refused, "force=true") != null);
    try testing.expectEqualStrings("outside-after-cp2\n", try f.get("pkg/sub/a.txt"));

    // Writing through the subdirectory context after cp2 is tracked relative to store root.
    try testing.expect(!(try harness_files.write(
        f.arena(),
        &ctx,
        harness_files.Args.parse(f.arena(), "{\"path\":\"a.txt\",\"content\":\"v3\\n\"}"),
        false,
    )).failed);
    try testing.expectEqualStrings(
        "Files restored (1): pkg/sub/a.txt",
        rewind_now(&undo, f.arena(), false),
    );
    try testing.expectEqualStrings("v2\n", try f.get("pkg/sub/a.txt"));
}
