//! The files a bash command changed: git's status after it, the files written since it started
//! (their mtime), and the files gone since the last look at the repository (a deleted file keeps
//! no mtime). One git status per command; a command that only looks gets none (`looks_only`).
//!
//! The status reads a runner-private copy of the repository's index (`GIT_INDEX_FILE`) with
//! git's untracked cache on: warm calls skip the folders that did not change. The copy is made
//! again when the real index changes; the real index and the repository config are never
//! written. When the private index fails, the status is the ordinary one.

const ChangedFiles = @This();

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

gpa: std.mem.Allocator,
io: Io,
mutex: Io.Mutex = .init,
/// Each repository's deleted paths at the last look; a slot with an empty root is free.
repos: [REPOS_MAX]Repo = @splat(.{}),
/// Each repository's private index; a slot with an empty root is free. Under `mutex`, except
/// the `state` of a busy slot, which only its owner uses.
indexes: [REPOS_MAX]PrivateIndex = @splat(.{}),
/// The folder of the private index files, made at the first status.
index_dir: IndexDir = .{},
/// Counts the claims of `indexes`: the slot with the smallest `last_use` is reused first.
uses: u64 = 0,

/// The most repositories whose deleted files are kept; past them the oldest slot is reused.
const REPOS_MAX: u32 = 8;
/// The most deleted paths kept per repository.
const GONE_MAX: u32 = 4096;
/// The deepest folder that `git_root` walks up from.
const ROOT_DEPTH_MAX: u32 = 64;
const GIT_TIMEOUT_MS: u32 = 10_000;
const STATUS_BYTES_MAX: u32 = 16 << 20;

const Repo = struct {
    root: std.ArrayList(u8) = .empty,
    /// The deleted paths, each followed by a NUL byte.
    gone: std.ArrayList(u8) = .empty,
};

/// The private index needs `/usr/bin/env` to add `GIT_INDEX_FILE` to the inherited environment.
const PRIVATE_INDEX = switch (builtin.os.tag) {
    .windows, .wasi => false,
    else => true,
};
const INDEX_DIR_MODE: Io.File.Permissions = if (PRIVATE_INDEX)
    @fromBackingInt(0o700)
else
    .default_dir;
const INDEX_FILE_MODE: Io.File.Permissions = if (PRIVATE_INDEX)
    @fromBackingInt(0o600)
else
    .default_file;
/// The largest `.git` file (`gitdir: PATH`) that is read.
const GIT_FILE_BYTES_MAX: u32 = 4096;
/// The suffixes of a private index file: the copy before its rename and git's lock.
const INDEX_SUFFIXES = [_][]const u8{ "", ".new", ".lock" };

/// The metadata of the real index at the last copy: git replaces the index file on each write.
pub const IndexFingerprint = struct {
    inode: Io.File.INode,
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,

    pub fn of(stat: Io.File.Stat) IndexFingerprint {
        return .{
            .inode = stat.inode,
            .size = stat.size,
            .mtime_ns = stat.mtime.nanoseconds,
            .ctime_ns = stat.ctime.nanoseconds,
        };
    }

    pub fn eql(a: IndexFingerprint, b: IndexFingerprint) bool {
        return a.inode == b.inode and a.size == b.size and a.mtime_ns == b.mtime_ns and
            a.ctime_ns == b.ctime_ns;
    }
};

/// A synced private copy of a repository's git index, leased until `release_index`.
pub const IndexLease = struct {
    slot: u32,
    path: []const u8,
};

const PrivateIndexState = union(enum) {
    /// No private file, or one that is not trusted.
    absent,
    /// The private file is a copy of the real index with this fingerprint.
    synced: IndexFingerprint,
};

const PrivateIndex = struct {
    root: std.ArrayList(u8) = .empty,
    state: PrivateIndexState = .absent,
    /// A status uses the file: no other status and no reuse of the slot.
    busy: bool = false,
    last_use: u64 = 0,
};

const IndexDirState = enum { unset, ready, failed };

const IndexDir = struct {
    state: IndexDirState = .unset,
    /// The absolute path when `ready`.
    path: []u8 = &.{},
};

/// The way `sync` made the private index match the real one.
const Sync = enum { reused, copied };

/// The end of one git run.
const GitRun = union(enum) {
    output: []const u8,
    failed,
    canceled,
};

/// Commands that only look: no git status after them.
const READ_ONLY = [_][]const u8{
    "ls",         "cat",       "head",       "tail",    "wc",       "grep",
    "rg",         "find",      "fd",         "git log", "git show", "git diff",
    "git status", "git blame", "git branch", "pwd",     "echo",     "which",
    "stat",       "file",      "tree",       "du",      "df",       "ps",
    "env",        "date",      "uname",
};

pub fn init(gpa: std.mem.Allocator, io: Io) ChangedFiles {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(changed: *ChangedFiles) void {
    for (&changed.repos) |*repo| {
        repo.root.deinit(changed.gpa);
        repo.gone.deinit(changed.gpa);
    }
    for (&changed.indexes) |*index| {
        assert(!index.busy);
        index.root.deinit(changed.gpa);
    }
    switch (changed.index_dir.state) {
        .ready => {
            const path = changed.index_dir.path;
            Io.Dir.cwd().deleteTree(changed.io, path) catch |err| {
                std.log.warn("changed files: {s} not removed: {t}", .{ path, err });
            };
            changed.gpa.free(changed.index_dir.path);
        },
        .unset, .failed => {},
    }
    changed.* = undefined;
}

/// The command only reads: one read-only program with no redirect, chain, pipe or
/// substitution.
pub fn looks_only(command: []const u8) bool {
    const trimmed = std.mem.trim(u8, command, " \t\r\n\x0b\x0c");
    if (std.mem.findAny(u8, trimmed, ">;&|$`(") != null) return false;
    for (READ_ONLY) |program| {
        if (!std.mem.startsWith(u8, trimmed, program)) continue;
        if (trimmed.len == program.len or trimmed[program.len] == ' ') return true;
    }
    return false;
}

/// The repository folder that holds `dir`: the nearest one with a `.git`; null for none. The
/// file system root is not looked at.
pub fn git_root(arena: std.mem.Allocator, io: Io, dir: []const u8) error{OutOfMemory}!?[]const u8 {
    var current = dir;
    for (0..ROOT_DEPTH_MAX) |_| {
        const marker = try std.fs.path.join(arena, &.{ current, ".git" });
        if (Io.Dir.cwd().statFile(io, marker, .{})) |_| {
            return current;
        } else |_| {}
        const at = std.mem.findScalarLast(u8, current, '/') orelse return null;
        if (at == 0) return null;
        current = current[0..at];
    }
    return null;
}

/// The files of the repository at `root` that the command changed since `start`, sorted, in
/// `arena`. Empty when git fails.
pub fn since(
    changed: *ChangedFiles,
    arena: std.mem.Allocator,
    root: []const u8,
    start: Io.Timestamp,
) error{OutOfMemory}![]const []const u8 {
    const io = changed.io;
    const status = try changed.status_of(arena, root) orelse return &.{};
    var found: std.ArrayList([]const u8) = .empty;
    var gone: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, status, 0);
    while (entries.next()) |entry| {
        if (entry.len < 4) continue;
        const state = entry[0..2];
        const path = entry[3..];
        // A rename or a copy: the old name follows.
        if (state[0] == 'R' or state[0] == 'C') _ = entries.next();
        if (std.mem.findScalar(u8, state, 'D') != null) {
            try gone.append(arena, path);
            continue;
        }
        const full = try std.fs.path.join(arena, &.{ root, path });
        const stat = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        if (stat.mtime.nanoseconds >= start.nanoseconds) try found.append(arena, path);
    }
    try changed.add_gone(arena, root, gone.items, &found);
    std.mem.sort([]const u8, found.items, {}, less);
    return found.items;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Adds the deleted paths that were not deleted at the last look (all of them at the first
/// look), then keeps `gone` as the repository's deleted paths.
fn add_gone(
    changed: *ChangedFiles,
    arena: std.mem.Allocator,
    root: []const u8,
    gone: []const []const u8,
    found: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    changed.mutex.lockUncancelable(changed.io);
    defer changed.mutex.unlock(changed.io);
    const repo, const had = changed.repo_of(root);
    for (gone) |path| {
        if (had and seen(repo.gone.items, path)) continue;
        try found.append(arena, path);
    }
    repo.gone.clearRetainingCapacity();
    for (gone[0..@min(gone.len, GONE_MAX)]) |path| {
        try repo.gone.ensureUnusedCapacity(changed.gpa, path.len + 1);
        repo.gone.appendSliceAssumeCapacity(path);
        repo.gone.appendAssumeCapacity(0);
    }
    if (!had) {
        repo.root.clearRetainingCapacity();
        try repo.root.appendSlice(changed.gpa, root);
    }
}

/// The slot of `root` and true, or a free (else the first) slot and false. Under `mutex`.
fn repo_of(changed: *ChangedFiles, root: []const u8) struct { *Repo, bool } {
    assert(root.len > 0);
    for (&changed.repos) |*repo| {
        if (std.mem.eql(u8, repo.root.items, root)) return .{ repo, true };
    }
    for (&changed.repos) |*repo| {
        if (repo.root.items.len == 0) return .{ repo, false };
    }
    return .{ &changed.repos[0], false };
}

fn seen(list: []const u8, path: []const u8) bool {
    var paths = std.mem.splitScalar(u8, list, 0);
    while (paths.next()) |entry| {
        if (std.mem.eql(u8, entry, path)) return true;
    }
    return false;
}

/// Acquires a synced private copy of the real index of `root` (with untracked cache enabled
/// when git writes it). Caller must pair every non-null return with `release_index`.
pub fn acquire_index(
    changed: *ChangedFiles,
    arena: std.mem.Allocator,
    root: []const u8,
) error{OutOfMemory}!?IndexLease {
    if (comptime !PRIVATE_INDEX) return null;
    const slot = changed.claim(root) orelse return null;
    errdefer changed.release(slot);
    const real = try real_index_path(arena, changed.io, root) orelse {
        changed.release(slot);
        return null;
    };
    _ = try changed.sync(arena, slot, real) orelse {
        changed.release(slot);
        return null;
    };
    const path = try changed.index_file(arena, slot, "");
    return .{ .slot = slot, .path = path };
}

/// Releases a leased private index slot. When `ok` is false, drops the private copy so a
/// broken index is not reused.
pub fn release_index(changed: *ChangedFiles, slot: u32, ok: bool) void {
    if (!ok) changed.drop_index(slot);
    changed.release(slot);
}

/// The status of `root` through its private index; the ordinary `git_status` when no slot is
/// free, the private index cannot be made, or git fails with it (the file is then dropped).
fn status_of(
    changed: *ChangedFiles,
    arena: std.mem.Allocator,
    root: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (comptime !PRIVATE_INDEX) return git_status(arena, changed.io, root);
    const slot = changed.claim(root) orelse return git_status(arena, changed.io, root);
    defer changed.release(slot);
    switch (try changed.private_status(arena, root, slot)) {
        .output => |output| return output,
        .canceled => {
            changed.drop_index(slot);
            return null;
        },
        .failed => {
            changed.drop_index(slot);
            return git_status(arena, changed.io, root);
        },
    }
}

/// Marks the private index slot of `root` busy: its own, a free one, else the least recently
/// used one that is not busy (its file is removed). Null: the folder is missing or every slot
/// is busy.
fn claim(changed: *ChangedFiles, root: []const u8) ?u32 {
    assert(root.len > 0);
    changed.mutex.lockUncancelable(changed.io);
    defer changed.mutex.unlock(changed.io);
    if (!changed.make_index_dir()) return null;
    changed.uses += 1;
    for (&changed.indexes, 0..) |*index, slot| {
        if (!std.mem.eql(u8, index.root.items, root)) continue;
        if (index.busy) return null;
        index.busy = true;
        index.last_use = changed.uses;
        return @intCast(slot);
    }
    var chosen: ?u32 = null;
    for (&changed.indexes, 0..) |*index, slot| {
        if (index.busy) continue;
        if (index.root.items.len == 0) {
            chosen = @intCast(slot);
            break;
        }
        if (chosen == null or index.last_use < changed.indexes[chosen.?].last_use) {
            chosen = @intCast(slot);
        }
    }
    const slot = chosen orelse return null;
    const index = &changed.indexes[slot];
    changed.drop_index(slot);
    index.root.clearRetainingCapacity();
    index.root.appendSlice(changed.gpa, root) catch {
        index.root.clearRetainingCapacity();
        return null;
    };
    index.busy = true;
    index.last_use = changed.uses;
    return slot;
}

fn release(changed: *ChangedFiles, slot: u32) void {
    changed.mutex.lockUncancelable(changed.io);
    defer changed.mutex.unlock(changed.io);
    assert(changed.indexes[slot].busy);
    changed.indexes[slot].busy = false;
}

/// Makes the private folder once (0700 under `TMPDIR`, else `/tmp`); false when it failed.
/// Under `mutex`.
fn make_index_dir(changed: *ChangedFiles) bool {
    switch (changed.index_dir.state) {
        .ready => return true,
        .failed => return false,
        .unset => {},
    }
    changed.index_dir.state = .failed;
    var raw: [8]u8 = undefined;
    changed.io.randomSecure(&raw) catch return false;
    const path = std.fmt.allocPrint(changed.gpa, "{s}/ymir-index-{s}", .{
        temp_base(),
        &std.fmt.bytesToHex(raw, .lower),
    }) catch return false;
    Io.Dir.cwd().createDir(changed.io, path, INDEX_DIR_MODE) catch {
        changed.gpa.free(path);
        return false;
    };
    changed.index_dir = .{ .state = .ready, .path = path };
    return true;
}

/// The absolute temp folder: `TMPDIR` when it is absolute, else `/tmp`.
fn temp_base() []const u8 {
    if (builtin.link_libc) {
        if (std.c.getenv("TMPDIR")) |value| {
            const text = std.mem.trimEnd(u8, std.mem.span(value), "/");
            if (text.len > 0 and text[0] == '/') return text;
        }
    }
    return "/tmp";
}

/// The path of the private index file of `slot` with `suffix`, in `arena`.
fn index_file(
    changed: *const ChangedFiles,
    arena: std.mem.Allocator,
    slot: u32,
    suffix: []const u8,
) error{OutOfMemory}![]const u8 {
    assert(changed.index_dir.state == .ready);
    return std.fmt.allocPrint(arena, "{s}/index-{d}{s}", .{ changed.index_dir.path, slot, suffix });
}

/// Removes the private index files of `slot`; its state becomes `absent`. The caller owns the
/// slot: busy, or under `mutex`.
fn drop_index(changed: *ChangedFiles, slot: u32) void {
    changed.indexes[slot].state = .absent;
    if (changed.index_dir.state != .ready) return;
    for (INDEX_SUFFIXES) |suffix| {
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}/index-{d}{s}", .{
            changed.index_dir.path,
            slot,
            suffix,
        }) catch continue;
        remove_file(changed.io, path);
    }
}

/// `git status` of `root` with the private index of the busy `slot`, synced first. git may
/// write its untracked cache into the private file only: the optional locks stay on for it.
fn private_status(
    changed: *ChangedFiles,
    arena: std.mem.Allocator,
    root: []const u8,
    slot: u32,
) error{OutOfMemory}!GitRun {
    const real = try real_index_path(arena, changed.io, root) orelse return .failed;
    _ = try changed.sync(arena, slot, real) orelse return .failed;
    const assign = try std.fmt.allocPrint(arena, "GIT_INDEX_FILE={s}", .{
        try changed.index_file(arena, slot, ""),
    });
    return run_git(arena, changed.io, &.{
        "/usr/bin/env",                  assign,                     "GIT_OPTIONAL_LOCKS=1",
        "git",                           "-C",                       root,
        "-c",                            "core.untrackedCache=true", "-c",
        "status.showUntrackedFiles=all", "-c",                       "core.splitIndex=false",
        "status",                        "--porcelain=v1",           "-z",
        "--untracked-files=all",
    });
}

/// The real index of the repository at `root`: `.git/index`, or for a linked worktree (a
/// `.git` file `gitdir: PATH`) `PATH/index`. Null when `.git` is neither.
pub fn real_index_path(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
) error{OutOfMemory}!?[]const u8 {
    const marker = try std.fs.path.join(arena, &.{ root, ".git" });
    const stat = Io.Dir.cwd().statFile(io, marker, .{}) catch return null;
    switch (stat.kind) {
        .directory => return try std.fs.path.join(arena, &.{ marker, "index" }),
        .file => {},
        else => return null,
    }
    var buffer: [GIT_FILE_BYTES_MAX]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, marker, &buffer) catch return null;
    const line = std.mem.trim(u8, text, " \t\r\n");
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const gitdir = std.mem.trim(u8, line[prefix.len..], " \t");
    if (gitdir.len == 0) return null;
    if (std.fs.path.isAbsolute(gitdir)) return try std.fs.path.join(arena, &.{ gitdir, "index" });
    return try std.fs.path.join(arena, &.{ root, gitdir, "index" });
}

/// Makes the private index of the busy `slot` a copy of the real index at `real`: kept when
/// the real index has the synced fingerprint and the private file is there, else copied with
/// the real modify time (git's racy-entry check compares it) and renamed into place. Null when
/// a file step fails.
fn sync(
    changed: *ChangedFiles,
    arena: std.mem.Allocator,
    slot: u32,
    real: []const u8,
) error{OutOfMemory}!?Sync {
    const io = changed.io;
    const index = &changed.indexes[slot];
    assert(index.busy);
    const cwd = Io.Dir.cwd();
    const source = cwd.openFile(io, real, .{}) catch return null;
    defer source.close(io);
    const stat = source.stat(io) catch return null;
    const now: IndexFingerprint = .of(stat);
    const path = try changed.index_file(arena, slot, "");
    switch (index.state) {
        .synced => |was| if (was.eql(now)) {
            if (cwd.statFile(io, path, .{})) |_| return .reused else |_| {}
        },
        .absent => {},
    }
    index.state = .absent;
    const fresh = try changed.index_file(arena, slot, ".new");
    copy_file(io, source, fresh, stat.mtime) catch {
        remove_file(io, fresh);
        return null;
    };
    cwd.rename(fresh, cwd, path, io) catch {
        remove_file(io, fresh);
        return null;
    };
    index.state = .{ .synced = now };
    return .copied;
}

/// Removes the file at `path`; a missing file is no error.
fn remove_file(io: Io, path: []const u8) void {
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("changed files: {s} not removed: {t}", .{ path, err }),
    };
}

/// Writes the rest of `source` to a new file at `path` (mode 0600) with modify time `mtime`.
fn copy_file(io: Io, source: Io.File, path: []const u8, mtime: Io.Timestamp) !void {
    const target = try Io.Dir.cwd().createFile(io, path, .{ .permissions = INDEX_FILE_MODE });
    defer target.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var write_buffer: [64 * 1024]u8 = undefined;
    var reader = source.reader(io, &read_buffer);
    var writer = target.writer(io, &write_buffer);
    _ = try reader.interface.streamRemaining(&writer.interface);
    try writer.interface.flush();
    try target.setTimestamps(io, .{ .modify_timestamp = .{ .new = mtime } });
}

/// `git status` of `root` (porcelain v1, NUL ends, every untracked file); null when it fails.
fn git_status(arena: std.mem.Allocator, io: Io, root: []const u8) error{OutOfMemory}!?[]const u8 {
    const run = try run_git(arena, io, &.{
        "git",            "-C", root,                    "--no-optional-locks", "status",
        "--porcelain=v1", "-z", "--untracked-files=all",
    });
    return switch (run) {
        .output => |output| output,
        .failed, .canceled => null,
    };
}

fn run_git(arena: std.mem.Allocator, io: Io, argv: []const []const u8) error{OutOfMemory}!GitRun {
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(GIT_TIMEOUT_MS),
        .clock = .awake,
    } };
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(STATUS_BYTES_MAX),
        .stderr_limit = .limited(STATUS_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            // Keep the request: the task's next cancelation point sees it too.
            io.recancel();
            return .canceled;
        },
        else => return .failed,
    };
    return if (result.term.eql(.success)) .{ .output = result.stdout } else .failed;
}

test {
    _ = @import("changed_files_profile_test.zig");
}

test "harness changed files: a command that only looks, and the repository root" {
    const testing = std.testing;
    try testing.expect(looks_only("ls -la"));
    try testing.expect(looks_only("  git status"));
    try testing.expect(looks_only("pwd"));
    try testing.expect(!looks_only("ls > out.txt"));
    try testing.expect(!looks_only("cat a | sort"));
    try testing.expect(!looks_only("echo $(touch x)"));
    try testing.expect(!looks_only("lsof"));
    try testing.expect(!looks_only("make"));
    try testing.expect(!looks_only("git commit -m x"));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "repo/.git");
    try tmp.dir.createDirPath(testing.io, "repo/a/b");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, "repo", arena);
    const deep = try std.fs.path.join(arena, &.{ base, "a", "b" });
    try testing.expectEqualStrings(base, (try git_root(arena, testing.io, deep)).?);
    try testing.expectEqualStrings(base, (try git_root(arena, testing.io, base)).?);
}

test "harness changed files: written and deleted files since the start, sorted" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const git = struct {
        fn run(a: std.mem.Allocator, dir: []const u8, args: []const []const u8) !void {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{ "git", "-C", dir, "-c", "user.name=t" });
            try argv.appendSlice(a, &.{ "-c", "user.email=t@t" });
            try argv.appendSlice(a, args);
            const result = try std.process.run(a, testing.io, .{ .argv = argv.items });
            try testing.expect(result.term.eql(.success));
        }
    };
    // skip: missing git binary on PATH.
    git.run(arena, root, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "old.txt", .data = "x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "x\n" });
    try git.run(arena, root, &.{ "add", "." });
    try git.run(arena, root, &.{ "commit", "-q", "-m", "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "before.txt", .data = "x\n" });
    const now_ns = Io.Timestamp.now(io, .real).nanoseconds;
    const before_stamp: Io.Timestamp = .{ .nanoseconds = now_ns - 2 * std.time.ns_per_s };
    try tmp.dir.setTimestamps(io, "before.txt", .{ .modify_timestamp = .{ .new = before_stamp } });

    var changed: ChangedFiles = .init(testing.allocator, io);
    defer changed.deinit();
    // A file written before the start is not the command's.
    const start: Io.Timestamp = .{ .nanoseconds = now_ns - std.time.ns_per_s };
    const after_stamp: Io.Timestamp = .{ .nanoseconds = now_ns };
    try tmp.dir.writeFile(io, .{ .sub_path = "z.txt", .data = "z\n" });
    try tmp.dir.setTimestamps(io, "z.txt", .{ .modify_timestamp = .{ .new = after_stamp } });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try tmp.dir.setTimestamps(io, "a.txt", .{ .modify_timestamp = .{ .new = after_stamp } });
    try tmp.dir.deleteFile(io, "old.txt");
    const first = try changed.since(arena, root, start);
    try testing.expectEqual(3, first.len);
    try testing.expectEqualStrings("a.txt", first[0]);
    try testing.expectEqualStrings("old.txt", first[1]);
    try testing.expectEqualStrings("z.txt", first[2]);
    // The deletion was seen: the next command did not make it.
    const next_start = Io.Timestamp.now(io, .real);
    const second = try changed.since(arena, root, next_start);
    try testing.expectEqual(0, second.len);
}

const ChangeStep = struct {
    /// Files to write: path and content.
    writes: []const [2][]const u8 = &.{},
    delete: []const u8 = "",
    stage: []const u8 = "",
    rename: [2][]const u8 = .{ "", "" },
    /// Files to write after the stage and the rename.
    then: []const [2][]const u8 = &.{},
    want: []const []const u8,
};

test "harness changed files: new, nested, same-size, deleted, staged and moved files" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const git = struct {
        const RunError = std.process.RunError || error{TestUnexpectedResult};
        const PutError = Io.Dir.CreateDirPathError || Io.Dir.WriteFileError;

        fn run(a: std.mem.Allocator, dir: []const u8, args: []const []const u8) RunError!void {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{ "git", "-C", dir, "-c", "user.name=t" });
            try argv.appendSlice(a, &.{ "-c", "user.email=t@t" });
            try argv.appendSlice(a, args);
            const result = try std.process.run(a, testing.io, .{ .argv = argv.items });
            try testing.expect(result.term.eql(.success));
        }
        fn put(dir: Io.Dir, path: []const u8, data: []const u8) PutError!void {
            if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
            try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
        }
    };
    // skip: missing git binary on PATH.
    git.run(arena, root, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try git.put(tmp.dir, "a.txt", "one\n");
    try git.put(tmp.dir, "src/b.txt", "two\n");
    try git.put(tmp.dir, "src/deep/c.txt", "three\n");
    try git.run(arena, root, &.{ "add", "-A" });
    try git.run(arena, root, &.{ "commit", "-q", "-m", "init" });
    var changed: ChangedFiles = .init(testing.allocator, io);
    defer changed.deinit();
    try testing.expectEqual(0, (try changed.since(arena, root, Io.Timestamp.now(io, .real))).len);
    const index_before = try tmp.dir.statFile(io, ".git/index", .{});
    const steps = [_]ChangeStep{
        .{ .writes = &.{.{ "src/new.txt", "n\n" }}, .want = &.{"src/new.txt"} },
        .{ .writes = &.{.{ "fresh/dir/x.txt", "x\n" }}, .want = &.{"fresh/dir/x.txt"} },
        .{ .writes = &.{.{ "src/deep/more/y.txt", "y\n" }}, .want = &.{"src/deep/more/y.txt"} },
        // The same size as before.
        .{ .writes = &.{.{ "src/b.txt", "TWO\n" }}, .want = &.{"src/b.txt"} },
        .{ .delete = "a.txt", .want = &.{"a.txt"} },
        .{
            .writes = &.{.{ "staged.txt", "s\n" }},
            .stage = "staged.txt",
            .then = &.{.{ "staged.txt", "S2\n" }},
            .want = &.{"staged.txt"},
        },
        // A moved file keeps its time: only the new file is listed.
        .{
            .rename = .{ "fresh", "moved" },
            .then = &.{.{ "moved/dir/z.txt", "z\n" }},
            .want = &.{"moved/dir/z.txt"},
        },
    };
    const base_ns = Io.Timestamp.now(io, .real).nanoseconds;
    for (steps, 0..) |step, index| {
        const start: Io.Timestamp = .{
            .nanoseconds = base_ns + @as(i96, @intCast(index + 1)) * std.time.ns_per_s,
        };
        for (step.writes) |write| {
            try git.put(tmp.dir, write[0], write[1]);
            try tmp.dir.setTimestamps(io, write[0], .{ .modify_timestamp = .{ .new = start } });
        }
        if (step.delete.len > 0) try tmp.dir.deleteFile(io, step.delete);
        if (step.stage.len > 0) try git.run(arena, root, &.{ "add", step.stage });
        if (step.rename[0].len > 0) try tmp.dir.rename(step.rename[0], tmp.dir, step.rename[1], io);
        for (step.then) |write| {
            try git.put(tmp.dir, write[0], write[1]);
            try tmp.dir.setTimestamps(io, write[0], .{ .modify_timestamp = .{ .new = start } });
        }
        const got = try changed.since(arena, root, start);
        if (got.len != step.want.len) {
            std.debug.print("step {d}: got {d} paths\n", .{ index, got.len });
            return error.TestUnexpectedResult;
        }
        for (step.want, got) |want, path| try testing.expectEqualStrings(want, path);
        // Before the stage, the user's index is not written.
        if (index == 4) {
            const index_now = try tmp.dir.statFile(io, ".git/index", .{});
            try testing.expectEqual(index_before.mtime.nanoseconds, index_now.mtime.nanoseconds);
        }
    }
}

const TEST_FILE_BYTES_MAX = 1 << 20;

fn test_git(arena: std.mem.Allocator, dir: []const u8, args: []const []const u8) !void {
    const argv = try std.mem.concat(arena, []const u8, &.{
        &.{ "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" },
        &.{ "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null" },
        args,
    });
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    try std.testing.expect(result.term.eql(.success));
}

fn test_put(dir: Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(std.testing.io, parent);
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn test_slot(changed: *const ChangedFiles, root: []const u8) ?u32 {
    for (&changed.indexes, 0..) |*index, slot| {
        if (std.mem.eql(u8, index.root.items, root)) return @intCast(slot);
    }
    return null;
}

/// The real index's fingerprint differs from the one the slot of `root` synced.
fn test_real_changed(changed: *ChangedFiles, arena: std.mem.Allocator, root: []const u8) !bool {
    const real = (try real_index_path(arena, changed.io, root)).?;
    const stat = try Io.Dir.cwd().statFile(changed.io, real, .{});
    return switch (changed.indexes[test_slot(changed, root).?].state) {
        .synced => |was| !was.eql(.of(stat)),
        .absent => true,
    };
}

/// The private status of `root` is byte for byte the ordinary one, and its slot holds the real
/// index's fingerprint.
fn test_same_status(changed: *ChangedFiles, arena: std.mem.Allocator, root: []const u8) !void {
    const testing = std.testing;
    const want = (try git_status(arena, changed.io, root)).?;
    const got = (try changed.status_of(arena, root)).?;
    try testing.expectEqualStrings(want, got);
    try testing.expect(!try test_real_changed(changed, arena, root));
}

test "harness changed files: the private index is made once, then reused with the untracked cache" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(arena, root, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_put(tmp.dir, ".gitignore", "*.log\nbuild/\n");
    try test_put(tmp.dir, "a.txt", "one\n");
    try test_put(tmp.dir, "src/b.txt", "two\n");
    try test_put(tmp.dir, "src/deep/c.txt", "three\n");
    try test_git(arena, root, &.{ "add", "-A" });
    try test_git(arena, root, &.{ "commit", "-qm", "init" });
    const limit: Io.Limit = .limited(TEST_FILE_BYTES_MAX);
    const index_before = try tmp.dir.readFileAlloc(io, ".git/index", arena, limit);
    const config_before = try tmp.dir.readFileAlloc(io, ".git/config", arena, limit);

    var changed: ChangedFiles = .init(testing.allocator, io);
    var live = true;
    defer if (live) changed.deinit();
    try testing.expectEqual(0, (try changed.since(arena, root, Io.Timestamp.now(io, .real))).len);
    try testing.expectEqual(IndexDirState.ready, changed.index_dir.state);
    const slot = test_slot(&changed, root).?;
    try testing.expect(!changed.indexes[slot].busy);
    const private = try changed.index_file(arena, slot, "");
    // git writes the private file with its own mode: the folder keeps others out.
    const folder_stat = try Io.Dir.cwd().statFile(io, changed.index_dir.path, .{});
    try testing.expectEqual(0o700, @backingInt(folder_stat.permissions) & 0o777);
    // git wrote its untracked cache into the private file, not into the real index.
    const cached = try Io.Dir.cwd().readFileAlloc(io, private, arena, limit);
    try testing.expect(std.mem.find(u8, cached, "UNTR") != null);
    try testing.expect(std.mem.find(u8, index_before, "UNTR") == null);
    // A warm call with the same real index reuses the private file.
    {
        const claimed = changed.claim(root).?;
        defer changed.release(claimed);
        try testing.expectEqual(slot, claimed);
        const real = (try real_index_path(arena, io, root)).?;
        try testing.expectEqual(Sync.reused, (try changed.sync(arena, slot, real)).?);
    }
    // New nested folders, ignored files, a change and a deletion.
    try test_put(tmp.dir, "fresh/dir/deep/x.txt", "x\n");
    try test_put(tmp.dir, "src/deep/more/y.txt", "y\n");
    try test_put(tmp.dir, "trace.log", "ignored\n");
    try test_put(tmp.dir, "build/out.o", "ignored\n");
    try test_put(tmp.dir, "src/b.txt", "TWO\n");
    try tmp.dir.deleteFile(io, "a.txt");
    try test_same_status(&changed, arena, root);
    const got = try changed.since(arena, root, .{ .nanoseconds = 0 });
    const want = [_][]const u8{
        "a.txt",
        "fresh/dir/deep/x.txt",
        "src/b.txt",
        "src/deep/more/y.txt",
    };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
    // A new file in a folder the cache knows, and one in an ignored folder.
    try test_put(tmp.dir, "fresh/dir/deep/z.txt", "z\n");
    try test_put(tmp.dir, "build/more/o.o", "ignored\n");
    try test_same_status(&changed, arena, root);
    try testing.expectEqualSlices(u8, index_before, try tmp.dir.readFileAlloc(
        io,
        ".git/index",
        arena,
        .limited(TEST_FILE_BYTES_MAX),
    ));
    try testing.expectEqualSlices(u8, config_before, try tmp.dir.readFileAlloc(
        io,
        ".git/config",
        arena,
        .limited(TEST_FILE_BYTES_MAX),
    ));
    // deinit removes the private folder.
    const folder = try arena.dupe(u8, changed.index_dir.path);
    live = false;
    changed.deinit();
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, folder, .{}));
}

test "harness changed files: a stage, unstage, reset or commit copies the real index again" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(arena, root, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_put(tmp.dir, "a.txt", "one\n");
    try test_put(tmp.dir, "src/b.txt", "two\n");
    try test_git(arena, root, &.{ "add", "-A" });
    try test_git(arena, root, &.{ "commit", "-qm", "init" });
    var changed: ChangedFiles = .init(testing.allocator, io);
    defer changed.deinit();
    try test_same_status(&changed, arena, root);
    const Step = struct { put: []const u8 = "", git: []const []const u8 };
    const steps = [_]Step{
        .{ .put = "new/n.txt", .git = &.{ "add", "new/n.txt" } },
        .{ .git = &.{ "reset", "-q" } },
        .{ .put = "src/b.txt", .git = &.{ "add", "-A" } },
        .{ .git = &.{ "commit", "-qm", "second" } },
        .{ .git = &.{ "mv", "a.txt", "moved.txt" } },
        .{ .git = &.{ "reset", "-q", "--hard", "HEAD~1" } },
    };
    for (steps) |step| {
        if (step.put.len > 0) try test_put(tmp.dir, step.put, "changed\n");
        try test_git(arena, root, step.git);
        try testing.expect(try test_real_changed(&changed, arena, root));
        try test_same_status(&changed, arena, root);
    }
    // Two statuses at once on one repository: one uses the private index, the other the
    // ordinary status; both see the same files.
    try test_put(tmp.dir, "c/d/e.txt", "e\n");
    var arena_a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_a.deinit();
    var arena_b: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_b.deinit();
    const zero: Io.Timestamp = .{ .nanoseconds = 0 };
    var first = io.async(since, .{ &changed, arena_a.allocator(), root, zero });
    var second = io.async(since, .{ &changed, arena_b.allocator(), root, zero });
    const got_a = try first.await(io);
    const got_b = try second.await(io);
    try testing.expect(got_a.len > 0);
    var found = false;
    for (got_a) |path| found = found or std.mem.eql(u8, path, "c/d/e.txt");
    try testing.expect(found);
    found = false;
    for (got_b) |path| found = found or std.mem.eql(u8, path, "c/d/e.txt");
    try testing.expect(found);
    try test_same_status(&changed, arena, root);
}

test "harness changed files: without a usable private index the status is the ordinary one" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDir(io, "repo", .default_dir);
    try tmp.dir.createDir(io, "bare", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const fresh = try tmp.dir.realPathFileAlloc(io, "bare", arena);
    // skip: missing git binary on PATH.
    test_git(arena, root, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_put(tmp.dir, "repo/a.txt", "one\n");
    try test_git(arena, root, &.{ "add", "-A" });
    try test_git(arena, root, &.{ "commit", "-qm", "init" });
    try test_put(tmp.dir, "repo/new/u.txt", "u\n");
    const want = (try git_status(arena, io, root)).?;
    // The private folder could not be made.
    {
        var changed: ChangedFiles = .init(testing.allocator, io);
        defer changed.deinit();
        changed.index_dir.state = .failed;
        try testing.expectEqualStrings(want, (try changed.status_of(arena, root)).?);
        try testing.expectEqual(null, test_slot(&changed, root));
    }
    var changed: ChangedFiles = .init(testing.allocator, io);
    defer changed.deinit();
    // A repository with no index yet: no private file.
    try test_git(arena, fresh, &.{ "init", "-q" });
    try test_put(tmp.dir, "bare/x/y.txt", "y\n");
    const fresh_want = (try git_status(arena, io, fresh)).?;
    try testing.expectEqualStrings(fresh_want, (try changed.status_of(arena, fresh)).?);
    const fresh_slot = test_slot(&changed, fresh).?;
    try testing.expect(changed.indexes[fresh_slot].state == .absent);
    const fresh_private = try changed.index_file(arena, fresh_slot, "");
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, fresh_private, .{}));
    // A busy slot: the ordinary status, the private file untouched.
    try test_same_status(&changed, arena, root);
    const slot = test_slot(&changed, root).?;
    {
        const claimed = changed.claim(root).?;
        defer changed.release(claimed);
        try testing.expectEqual(null, changed.claim(root));
        try testing.expectEqualStrings(want, (try changed.status_of(arena, root)).?);
    }
    // A private file removed by someone else is copied again, not trusted.
    const private = try changed.index_file(arena, slot, "");
    try Io.Dir.cwd().deleteFile(io, private);
    try test_same_status(&changed, arena, root);
    try testing.expect(changed.indexes[slot].state == .synced);
    _ = try Io.Dir.cwd().statFile(io, private, .{});
    // A private file git cannot read is dropped and the ordinary status answers.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = private, .data = "bad index" });
    const real = (try real_index_path(arena, io, root)).?;
    {
        const claimed = changed.claim(root).?;
        defer changed.release(claimed);
        try testing.expectEqual(Sync.reused, (try changed.sync(arena, claimed, real)).?);
    }
    try testing.expectEqualStrings(want, (try changed.status_of(arena, root)).?);
    try testing.expect(changed.indexes[slot].state == .absent);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, private, .{}));
}

test "harness changed files: a reused slot and deinit remove the private index files" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var changed: ChangedFiles = .init(testing.allocator, io);
    var live = true;
    defer if (live) changed.deinit();
    const cwd = Io.Dir.cwd();
    for (0..REPOS_MAX) |n| {
        const slot = changed.claim(try std.fmt.allocPrint(arena, "/r{d}", .{n})).?;
        defer changed.release(slot);
        for (INDEX_SUFFIXES) |suffix| {
            const path = try changed.index_file(arena, slot, suffix);
            try cwd.writeFile(io, .{ .sub_path = path, .data = "x" });
        }
    }
    // Slot 0 is used again: slot 1 is now the least recently used.
    changed.release(changed.claim("/r0").?);
    const slot = changed.claim("/other").?;
    try testing.expectEqual(1, slot);
    try testing.expectEqual(null, changed.claim("/other"));
    changed.release(slot);
    for (INDEX_SUFFIXES) |suffix| {
        const path = try changed.index_file(arena, 1, suffix);
        try testing.expectError(error.FileNotFound, cwd.statFile(io, path, .{}));
        _ = try cwd.statFile(io, try changed.index_file(arena, 0, suffix), .{});
    }
    const folder = try arena.dupe(u8, changed.index_dir.path);
    live = false;
    changed.deinit();
    try testing.expectError(error.FileNotFound, cwd.statFile(io, folder, .{}));
}
