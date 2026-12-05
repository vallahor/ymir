//! The files a bash command changed: git's status after it, the files written since it started
//! (their mtime), and the files gone since the last look at the repository (a deleted file keeps
//! no mtime). One git status per command; a command that only looks gets none (`looks_only`).

const ChangedFiles = @This();

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

gpa: std.mem.Allocator,
io: Io,
mutex: Io.Mutex = .init,
/// Each repository's deleted paths at the last look; a slot with an empty root is free.
repos: [REPOS_MAX]Repo = @splat(.{}),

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
    const status = try git_status(arena, io, root) orelse return &.{};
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

/// `git status` of `root` (porcelain v1, NUL ends, every untracked file); null when it fails.
fn git_status(arena: std.mem.Allocator, io: Io, root: []const u8) error{OutOfMemory}!?[]const u8 {
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(GIT_TIMEOUT_MS),
        .clock = .awake,
    } };
    const result = std.process.run(arena, io, .{
        .argv = &.{
            "git",            "-C", root,                    "--no-optional-locks", "status",
            "--porcelain=v1", "-z", "--untracked-files=all",
        },
        .stdout_limit = .limited(STATUS_BYTES_MAX),
        .stderr_limit = .limited(STATUS_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            // Keep the request: the task's next cancelation point sees it too.
            io.recancel();
            return null;
        },
        else => return null,
    };
    return if (result.term.success()) result.stdout else null;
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
            try testing.expect(result.term.success());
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
            try testing.expect(result.term.success());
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
