//! The print of a working tree: two prints of one tree are equal while no file changed, so a
//! batch that changed a file without an edit (a shell command, a script) shows as a change.
//! Inside git the print covers each file under the folder that differs from a base commit or is
//! untracked, with its content (past `FILE_BYTES_MAX`, its size and change time) or its absence.
//! A commit, a log or a status changes no file and so no print. Outside git it covers the names,
//! sizes and change times of the files. The walk skips hidden folders.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const XxHash3 = std.hash.XxHash3;

/// The outside-git walk finishes its current directory when this entry count is reached.
pub const SCAN_ENTRIES_MAX = 20_000;
/// A larger file's print is its size and change time, not its content.
pub const FILE_BYTES_MAX = 1 << 20;
const git_run = @import("../git/run.zig");

/// The bytes of one git output read at most.
const GIT_OUTPUT_MAX = 1 << 20;
/// The length of the longest commit id (SHA-256).
const BASE_MAX = 64;
/// The hash of a clean git work tree with no changed or untracked files.
const CLEAN_GIT_HASH: u64 = 1;

pub const Print = struct {
    hash: u64 = 0,
    git: bool = false,
    /// The commit a git print compares the work tree to: HEAD at the first print of a
    /// comparison. Empty: no commit yet, so every file differs from the empty tree.
    base: [BASE_MAX]u8 = @splat(0),
    base_len: u8 = 0,

    pub fn base_id(print: *const Print) []const u8 {
        return print.base[0..print.base_len];
    }
};

/// A complete print for result reuse. Unlike the trace display, an incomplete scan is a miss.
pub const Proof = [32]u8;

pub const Tree = struct {
    io: Io,
    cwd: []const u8,
    git_env: ?*const std.process.Environ.Map = null,

    /// The print of the tree at `cwd`. `from`: an earlier git print whose base this one keeps, so
    /// a commit since then changes no print.
    pub fn take(tree: Tree, gpa: Allocator, from: Print) error{OutOfMemory}!Print {
        const io = tree.io;
        const cwd = tree.cwd;
        assert(cwd.len > 0);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const untracked = (try git(
            arena,
            tree,
            &.{ "ls-files", "-o", "--exclude-standard", "-z" },
        )).successful() orelse return walk(arena, io, cwd);
        var print: Print = .{ .git = true };
        if (from.git) {
            print.base = from.base;
            print.base_len = from.base_len;
        } else if ((try git(arena, tree, &.{
            "rev-parse", "--verify", "-q", "HEAD",
        })).successful()) |head| {
            const id = std.mem.trim(u8, head, " \t\r\n");
            if (id.len <= BASE_MAX) {
                @memcpy(print.base[0..id.len], id);
                print.base_len = @intCast(id.len);
            }
        }
        // Its commit is gone: the print differs from the earlier one.
        const differ = if (print.base_len > 0)
            (try git(arena, tree, &.{
                "diff",
                print.base_id(),
                "--name-only",
                "-z",
                "--relative",
                "--no-renames",
                "--no-ext-diff",
                "--no-textconv",
            })).successful() orelse "\x00[base gone]"
        else
            (try git(arena, tree, &.{ "ls-files", "-c", "-z" })).output;
        var names: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ differ, untracked }) |list| {
            var parts = std.mem.splitScalar(u8, list, 0);
            while (parts.next()) |name| {
                if (name.len > 0) try names.append(arena, name);
            }
        }
        std.mem.sort([]const u8, names.items, {}, less);
        var hash: u64 = CLEAN_GIT_HASH;
        for (names.items, 0..) |name, index| {
            // Committed since the base: listed as changed and as untracked.
            if (index > 0 and std.mem.eql(u8, names.items[index - 1], name)) continue;
            hash = XxHash3.hash(hash, name);
            const full = try std.fs.path.join(arena, &.{ cwd, name });
            var stamp = [2]i64{ -1, 0 };
            if (std.Io.Dir.cwd().statFile(io, full, .{})) |stat| {
                if (stat.size > FILE_BYTES_MAX) {
                    stamp = .{ @intCast(stat.size), @truncate(stat.mtime.nanoseconds) };
                } else if (std.Io.Dir.cwd().readFileAlloc(
                    io,
                    full,
                    gpa,
                    .limited(FILE_BYTES_MAX + 1),
                )) |data| {
                    // One file's bytes at a time in memory.
                    defer gpa.free(data);
                    stamp = .{ @intCast(data.len), 0 };
                    if (data.len > 0) hash = XxHash3.hash(hash, data);
                } else |_| {
                    stamp = .{ -2, 0 };
                }
            } else |_| {}
            hash = XxHash3.hash(hash, std.mem.asBytes(&stamp));
        }
        print.hash = hash;
        return print;
    }

    /// The same project files as the trace, with identity and change time for clean files too.
    /// A git command failure, an unreadable file or a scan limit is not proof of equality.
    pub fn proof(tree: Tree, gpa: Allocator) Allocator.Error!?Proof {
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const arena = memory.allocator();
        const listed = try git_run.run(arena, tree.io, tree.git_env, tree.cwd, &.{
            "ls-files", "-c", "-o", "--exclude-standard", "-z",
        }, GIT_OUTPUT_MAX);
        var names: std.ArrayList([]const u8) = .empty;
        if (listed.success and !listed.truncated) {
            var parts = std.mem.splitScalar(u8, listed.output, 0);
            while (parts.next()) |name| {
                if (name.len == 0) continue;
                if (names.items.len >= SCAN_ENTRIES_MAX) return null;
                try names.append(arena, name);
            }
        } else {
            if (listed.code != 128 or listed.truncated) return null;
            if (!try proof_walk(tree, arena, &names)) return null;
        }
        std.mem.sort([]const u8, names.items, {}, less);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(&.{@intFromBool(listed.success)});
        var bytes_left = proof_bytes_max;
        for (names.items, 0..) |name, index| {
            if (index > 0 and std.mem.eql(u8, names.items[index - 1], name)) continue;
            const full = try std.fs.path.join(arena, &.{ tree.cwd, name });
            hash.update(name);
            hash.update(&.{0});
            if (!proof_file(tree.io, full, &hash, &bytes_left)) return null;
        }
        return hash.finalResult();
    }

    pub const Diff = enum { unchanged, changed, head_moved };

    /// How the tree changed since `before`: unchanged (including a commit), moved to another
    /// HEAD with no new uncommitted work (fast-forward, merge, checkout), or changed.
    pub fn diff(tree: Tree, gpa: Allocator, before: Print) error{OutOfMemory}!Diff {
        if ((try tree.take(gpa, before)).hash == before.hash) return .unchanged;
        if (!before.git or before.base_len == 0) return .changed;
        const now = try tree.take(gpa, .{});
        if (now.base_len == 0 or std.mem.eql(u8, now.base_id(), before.base_id())) return .changed;
        if (now.hash == before.hash or now.hash == CLEAN_GIT_HASH) return .head_moved;
        return .changed;
    }

    /// The tree changed since `before`. A commit changes no print. A HEAD move (fast-forward,
    /// merge, checkout) brings in commits, not new work.
    pub fn differs(tree: Tree, gpa: Allocator, before: Print) error{OutOfMemory}!bool {
        return try tree.diff(gpa, before) == .changed;
    }
};

pub fn of(gpa: Allocator, io: Io, cwd: []const u8, from: Print) error{OutOfMemory}!Print {
    return (Tree{ .io = io, .cwd = cwd }).take(gpa, from);
}

pub fn changed(gpa: Allocator, io: Io, cwd: []const u8, before: Print) error{OutOfMemory}!bool {
    return (Tree{ .io = io, .cwd = cwd }).differs(gpa, before);
}

pub const git_environment = git_run.environment;

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Keep capped stdout even on failure: the unborn-tree index list uses that prefix. The read
/// blocks until git ends, with no time limit: a git cut short by a slow disk or a busy machine
/// would give a print that differs from the last one, a change no command made.
fn git(
    arena: Allocator,
    tree: Tree,
    args: []const []const u8,
) error{OutOfMemory}!git_run.Result {
    const io = tree.io;
    var started = try git_run.start(arena, io, tree.git_env, tree.cwd, args);
    const child = if (started.child) |*child| child else return .{};
    defer child.kill(io);
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    var output: std.ArrayList(u8) = .empty;
    reader.interface.appendRemaining(
        arena,
        &output,
        .limited(GIT_OUTPUT_MAX + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{
            .output = output.items[0..GIT_OUTPUT_MAX],
            .truncated = true,
        },
        error.ReadFailed => return .{},
    };
    const term = child.wait(io) catch return .{};
    const code: i32 = switch (term) {
        .exited => |exit| exit,
        else => -1,
    };
    return .{ .output = output.items, .success = term.success(), .code = code };
}

/// The print outside git: each file's path, size and change time, breadth first.
fn walk(arena: Allocator, io: Io, cwd: []const u8) error{OutOfMemory}!Print {
    var hash: u64 = 2;
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.append(arena, cwd);
    var seen: u32 = 0;
    var index: usize = 0;
    while (index < queue.items.len and seen < SCAN_ENTRIES_MAX) : (index += 1) {
        var folder = std.Io.Dir.cwd().openDir(
            io,
            queue.items[index],
            .{ .iterate = true },
        ) catch continue;
        defer folder.close(io);
        var entries = folder.iterate();
        while (true) {
            const entry = (entries.next(io) catch break) orelse break;
            seen +|= 1;
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            const full = try std.fs.path.join(arena, &.{ queue.items[index], entry.name });
            if (entry.kind == .directory) {
                try queue.append(arena, full);
                continue;
            }
            const stat = folder.statFile(io, entry.name, .{}) catch continue;
            const stamp = [2]i64{ @intCast(@min(
                stat.size,
                std.math.maxInt(i64),
            )), @truncate(stat.mtime.nanoseconds) };
            hash = XxHash3.hash(hash, full);
            hash = XxHash3.hash(hash, std.mem.asBytes(&stamp));
        }
    }
    return .{ .hash = hash };
}

/// No partial walk is suitable for reuse. Do not follow directory symlinks.
fn proof_walk(
    tree: Tree,
    arena: Allocator,
    names: *std.ArrayList([]const u8),
) Allocator.Error!bool {
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.append(arena, "");
    var index: u32 = 0;
    var seen: u32 = 0;
    while (index < queue.items.len) : (index += 1) {
        const relative = queue.items[index];
        const full = try std.fs.path.join(arena, &.{ tree.cwd, relative });
        var dir = Io.Dir.cwd().openDir(tree.io, full, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return false;
        defer dir.close(tree.io);
        var entries = dir.iterate();
        while (seen < SCAN_ENTRIES_MAX) {
            const entry = (entries.next(tree.io) catch return false) orelse break;
            seen += 1;
            // A failed git scan of a repository must not become a non-git proof.
            if (std.mem.eql(u8, entry.name, ".git")) return false;
            const name = try std.fs.path.join(arena, &.{ relative, entry.name });
            if (entry.kind == .directory) {
                try queue.append(arena, name);
            } else {
                try names.append(arena, name);
            }
        }
        if (seen >= SCAN_ENTRIES_MAX) return false;
    }
    return true;
}

const ProofHash = std.crypto.hash.sha2.Sha256;
const proof_bytes_max: u64 = 128 * 1024 * 1024;

fn proof_stamp(hash: *ProofHash, stat: Io.File.Stat) void {
    hash.update(std.mem.asBytes(&stat.inode));
    hash.update(std.mem.asBytes(&stat.size));
    var stamp: [32]u8 = undefined;
    std.mem.writeInt(i128, stamp[0..16], stat.mtime.nanoseconds, .little);
    std.mem.writeInt(i128, stamp[16..32], stat.ctime.nanoseconds, .little);
    hash.update(&stamp);
}

fn proof_file(io: Io, path: []const u8, hash: *ProofHash, bytes_left: *u64) bool {
    const cwd = Io.Dir.cwd();
    // An untracked pipe or device is not a test input we can fingerprint.
    const kind = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            hash.update(&.{0});
            return true;
        },
        else => return false,
    };
    if (kind.kind != .file) return false;
    const file = cwd.openFile(io, path, .{ .follow_symlinks = false }) catch return false;
    defer file.close(io);
    const before = file.stat(io) catch return false;
    if (before.kind != .file) return false;
    hash.update(&.{1});
    proof_stamp(hash, before);
    if (before.size > bytes_left.*) return false;
    bytes_left.* -= before.size;
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var left = before.size;
    while (left > 0) {
        const bytes = reader.interface.take(@intCast(@min(left, buffer.len))) catch return false;
        hash.update(bytes);
        left -= bytes.len;
    }
    const after = file.stat(io) catch return false;
    return before.size == after.size and before.mtime.nanoseconds == after.mtime.nanoseconds and
        before.ctime.nanoseconds == after.ctime.nanoseconds;
}

const testing = std.testing;

test "tree print: an inherited alternate index does not add clean files to the print" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tracked", .data = "one" });
    try run_git(io, cwd, &.{ "add", "tracked" });
    try run_git(io, cwd, &.{ "commit", "-qm", "initial" });
    const clean = try of(testing.allocator, io, cwd, .{});
    var parent = try testing.environ.createMap(testing.allocator);
    defer parent.deinit();
    const index = try std.fs.path.join(testing.allocator, &.{ cwd, ".git", "empty-index" });
    defer testing.allocator.free(index);
    try parent.put("GIT_INDEX_FILE", index);
    var env = try git_environment(testing.allocator, &parent);
    defer env.deinit();
    const tree: Tree = .{ .io = io, .cwd = cwd, .git_env = &env };
    try testing.expectEqual(clean, try tree.take(testing.allocator, .{}));
}

test "tree print: a wide last directory includes its last entry" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "wide", .default_dir);
    var dir = try tmp.dir.openDir(io, "wide", .{ .iterate = true });
    defer dir.close(io);
    for (0..SCAN_ENTRIES_MAX) |index| {
        var buf: [16]u8 = undefined;
        const name = try std.mem.print(&buf, "f{d}", .{index});
        (try dir.createFile(io, name, .{})).close(io);
    }
    var entries = dir.iterate();
    var last: [16]u8 = undefined;
    var len: usize = 0;
    while (try entries.next(io)) |entry| {
        len = entry.name.len;
        @memcpy(last[0..len], entry.name);
    }
    try testing.expect(len > 0);
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const before = try walk(scratch.allocator(), io, cwd);
    try dir.writeFile(io, .{ .sub_path = last[0..len], .data = "changed" });
    try testing.expect(before.hash != (try walk(scratch.allocator(), io, cwd)).hash);
}

fn run_git(io: Io, cwd: []const u8, args: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(
        arena_state.allocator(),
        &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false" },
    );
    try argv.appendSlice(arena_state.allocator(), args);
    const tree: Tree = .{ .io = io, .cwd = cwd };
    if (!(try git(arena_state.allocator(), tree, argv.items)).success) return error.GitFailed;
}

// reference: src/harness/outcome_ctx_test.odin:79
test "tree print: clean tree, edits, commits and later edits" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q" });
    try run_git(io, cwd, &.{ "add", "a.txt" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "a" });
    const clean = try of(gpa, io, cwd, .{});
    try testing.expectEqual(clean.hash, (try of(gpa, io, cwd, clean)).hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two\n" });
    try testing.expect((try of(gpa, io, cwd, .{})).hash != clean.hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "n\n" });
    const before = try of(gpa, io, cwd, .{});
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "b" });
    try run_git(io, cwd, &.{ "log", "-1" });
    try run_git(io, cwd, &.{"status"});
    try testing.expectEqual(before.hash, (try of(gpa, io, cwd, before)).hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "m\n" });
    try testing.expect((try of(gpa, io, cwd, before)).hash != before.hash);
}

// reference: src/harness/outcome_ctx_test.odin:106
test "tree print: a fast-forward changes the old-base hash but is not work" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q", "-b", "main" });
    try run_git(io, cwd, &.{ "add", "a.txt" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "a" });
    try run_git(io, cwd, &.{ "checkout", "-qb", "side" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b\n" });
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "b" });
    try run_git(io, cwd, &.{ "checkout", "-q", "main" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dirty.txt", .data = "d\n" });
    const before = try of(gpa, io, cwd, .{});
    try run_git(io, cwd, &.{ "merge", "-q", "--ff-only", "side" });
    try testing.expect((try of(gpa, io, cwd, before)).hash != before.hash);
    try testing.expect(!try changed(gpa, io, cwd, before));
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "three\n" });
    try testing.expect(try changed(gpa, io, cwd, before));
    try run_git(io, cwd, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try testing.expect(!try changed(gpa, io, cwd, before));
}

test "tree print: a shell change, a new file and a removal change the git print; a commit does not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    const first = try of(testing.allocator, io, cwd, .{});
    try testing.expect(first.git);
    try testing.expect(first.base_len > 0);
    try testing.expect(!try changed(testing.allocator, io, cwd, first));
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two" });
    try testing.expect(try changed(testing.allocator, io, cwd, first));
    const second = try of(testing.allocator, io, cwd, first);
    // A commit of the change: the print against the same base stays.
    try run_git(io, cwd, &.{ "commit", "-q", "-a", "-m", "b" });
    try testing.expect(!try changed(testing.allocator, io, cwd, second));
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "new" });
    try testing.expect(try changed(testing.allocator, io, cwd, second));
    const third = try of(testing.allocator, io, cwd, second);
    try tmp.dir.deleteFile(io, "a.txt");
    try testing.expect(try changed(testing.allocator, io, cwd, third));
}

test "tree print: a git of the print that runs past the git run time limit gives the same print" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    const clean = try of(testing.allocator, io, cwd, .{});
    // A FIFO as the excludes file: each git of the print that reads it waits in its open until a
    // writer opens the FIFO. The first writer comes past the time limit of `git_run`.
    const fifo = try std.fs.path.join(testing.allocator, &.{ cwd, ".git", "excludes" });
    defer testing.allocator.free(fifo);
    try run_shell(io, "mkfifo \"$0\"", fifo);
    try run_git(io, cwd, &.{ "config", "core.excludesFile", fifo });
    var seconds_buffer: [16]u8 = undefined;
    const seconds = try std.mem.print(
        &seconds_buffer,
        "{d}",
        .{@divCeil(git_run.TIMEOUT_MS, std.time.ms_per_s) + 1},
    );
    // Each open of the writer lets one waiting git read an empty file.
    var argv_buffer: [128]u8 = undefined;
    const script = try std.mem.print(
        &argv_buffer,
        "sleep {s}; i=0; while [ $i -lt 100000 ]; " ++
            "do exec 3<>\"$0\"; exec 3>&-; i=$((i+1)); done",
        .{seconds},
    );
    var opener = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", script, fifo },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer opener.kill(io);
    const slow = try of(testing.allocator, io, cwd, .{});
    try testing.expectEqual(clean, slow);
}

fn run_shell(io: Io, script: []const u8, argument: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", script, argument },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.ShellFailed;
}

test "tree print: after 32 MiB a small file still uses bytes, not modification time" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q" });
    for (0..32) |index| {
        var buf: [16]u8 = undefined;
        const name = try std.mem.print(&buf, "a{d}", .{index});
        const file = try tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        try file.setLength(io, FILE_BYTES_MAX);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "z", .data = "old" });
    const stat = try tmp.dir.statFile(io, "z", .{});
    const first = try of(testing.allocator, io, cwd, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "z", .data = "new" });
    try tmp.dir.setTimestamps(io, "z", .{ .modify_timestamp = .{ .new = stat.mtime } });
    const replaced = try changed(testing.allocator, io, cwd, first);
    try tmp.dir.writeFile(io, .{ .sub_path = "z", .data = "old" });
    try tmp.dir.setTimestamps(io, "z", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
    const touched = try changed(testing.allocator, io, cwd, first);
    try testing.expect(replaced);
    try testing.expect(!touched);
}

test "tree print: ignored state files are no change; tracked ones that change are a change" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    try tmp.dir.createDirPath(io, ".ymir/local");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-wal", .data = "w1" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    // A state file in the first commit: its later writes are changes, as for any tracked file.
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/.gitignore", .data = "*\n" });
    const first = try of(testing.allocator, io, cwd, .{});
    try testing.expect(!try changed(testing.allocator, io, cwd, first));
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-wal", .data = "w2" });
    try testing.expect(try changed(testing.allocator, io, cwd, first));
    // An untracked state file under the folder's own .gitignore is no part of the print.
    const second = try of(testing.allocator, io, cwd, first);
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-shm", .data = "s1" });
    try testing.expect(!try changed(testing.allocator, io, cwd, second));
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-shm", .data = "s2" });
    try testing.expect(!try changed(testing.allocator, io, cwd, second));
}

test "tree print: outside git the walk sees a new file and leaves hidden folders out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const first = try walk(arena_state.allocator(), io, cwd);
    try testing.expectEqual(first.hash, (try walk(arena_state.allocator(), io, cwd)).hash);
    try tmp.dir.createDirPath(io, ".hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden/x", .data = "x" });
    try testing.expectEqual(first.hash, (try walk(arena_state.allocator(), io, cwd)).hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "two" });
    try testing.expect(first.hash != (try walk(arena_state.allocator(), io, cwd)).hash);
}
