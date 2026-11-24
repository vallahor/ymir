//! The print of a working tree: two prints of one tree are equal while no file changed, so a
//! batch that changed a file without an edit (a shell command, a script) shows as a change.
//! Inside git the print covers each file under the folder that differs from a base commit or is
//! untracked, with its content (past `FILE_BYTES_MAX`, or past `CONTENT_BYTES_MAX` read in all, its
//! size and change time) or its absence.
//! A commit, a log or a status changes no file and so no print. Outside git it covers the names,
//! sizes and change times of the files (hidden folders left out, `SCAN_ENTRIES_MAX` at most).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const XxHash3 = std.hash.XxHash3;

/// The entries the walk outside git reads at most.
pub const SCAN_ENTRIES_MAX = 20_000;
/// A larger file's print is its size and change time, not its content.
pub const FILE_BYTES_MAX = 1 << 20;
/// The file bytes one print reads at most; past it each file's print is its size and change time.
pub const CONTENT_BYTES_MAX = 32 << 20;
/// The bytes of one git output read at most, and the time one git command may take.
const GIT_OUTPUT_MAX = 16 << 20;
const GIT_TIMEOUT_MS = 10_000;
const GIT_ARGS_MAX = 16;
/// The length of the longest commit id (SHA-256).
const BASE_MAX = 64;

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

/// The print of the tree at `cwd`. `from`: an earlier git print whose base this one keeps, so
/// a commit since then changes no print.
pub fn of(gpa: Allocator, io: Io, cwd: []const u8, from: Print) error{OutOfMemory}!Print {
    assert(cwd.len > 0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const untracked = try git(
        arena,
        io,
        cwd,
        &.{ "ls-files", "-o", "--exclude-standard", "-z" },
    ) orelse return walk(arena, io, cwd);
    var print: Print = .{ .git = true };
    if (from.git) {
        print.base = from.base;
        print.base_len = from.base_len;
    } else {
        try head_base(arena, io, cwd, &print);
    }
    // Its commit is gone: the print differs from the earlier one.
    const differ = if (print.base_len > 0)
        try git(arena, io, cwd, &.{
            "diff",
            print.base_id(),
            "--name-only",
            "-z",
            "--relative",
            "--no-renames",
            "--no-ext-diff",
            "--no-textconv",
        }) orelse "\x00[base gone]"
    else
        try git(arena, io, cwd, &.{ "ls-files", "-c", "-z" }) orelse "";
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ differ, untracked }) |list| {
        var parts = std.mem.splitScalar(u8, list, 0);
        while (parts.next()) |name| {
            if (name.len > 0) try names.append(arena, name);
        }
    }
    std.mem.sort([]const u8, names.items, {}, less);
    var hash: u64 = 1;
    var content_left: usize = CONTENT_BYTES_MAX;
    for (names.items, 0..) |name, index| {
        // Committed since the base: listed as changed and as untracked.
        if (index > 0 and std.mem.eql(u8, names.items[index - 1], name)) continue;
        hash = XxHash3.hash(hash, name);
        const full = try std.fs.path.join(arena, &.{ cwd, name });
        var stamp = [2]i64{ -1, 0 };
        if (std.Io.Dir.cwd().statFile(io, full, .{})) |stat| {
            if (stat.size > FILE_BYTES_MAX or stat.size > content_left) {
                stamp = .{ @intCast(stat.size), @truncate(stat.mtime.nanoseconds) };
            } else if (std.Io.Dir.cwd().readFileAlloc(
                io,
                full,
                gpa,
                .limited(FILE_BYTES_MAX + 1),
            )) |data| {
                // One file's bytes at a time in memory.
                defer gpa.free(data);
                content_left -|= data.len;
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

/// Sets `print`'s base to HEAD; no commit (or an id past `BASE_MAX`): no base.
fn head_base(arena: Allocator, io: Io, cwd: []const u8, print: *Print) error{OutOfMemory}!void {
    print.base_len = 0;
    const head = try git(arena, io, cwd, &.{ "rev-parse", "--verify", "-q", "HEAD" }) orelse
        return;
    const id = std.mem.trim(u8, head, " \t\r\n");
    if (id.len > BASE_MAX) return;
    @memcpy(print.base[0..id.len], id);
    print.base_len = @intCast(id.len);
}

/// What `changed` found: the answer, and the print `of(cwd, .{})` gives now when the check
/// took it on its way (null: not taken). A caller keeps that print as its next baseline
/// instead of a second print of the same tree.
pub const Change = struct {
    changed: bool,
    now: ?Print,
};

/// The tree changed since `before`. A commit changes no print. A fast-forward (HEAD moves to a
/// descendant of the base: a merge --ff-only, a pull) brings in commits, not new work: the tree
/// then compares against the new HEAD.
pub fn changed(gpa: Allocator, io: Io, cwd: []const u8, before: Print) error{OutOfMemory}!Change {
    const first = try of(gpa, io, cwd, before);
    // Not a git print: `of` reads no base from it, so this print is the fresh one.
    if (!before.git) return .{ .changed = first.hash != before.hash, .now = first };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (first.hash == before.hash) {
        // The same tree. It is the fresh print while HEAD is still the base it compares to.
        var fresh: Print = .{ .git = true };
        try head_base(arena, io, cwd, &fresh);
        const same = std.mem.eql(u8, fresh.base_id(), before.base_id());
        return .{ .changed = false, .now = if (same) first else null };
    }
    if (before.base_len == 0) return .{ .changed = true, .now = null };
    const now = try of(gpa, io, cwd, .{});
    if (now.base_len == 0 or std.mem.eql(u8, now.base_id(), before.base_id())) {
        return .{ .changed = true, .now = now };
    }
    const ancestor = try git(
        arena,
        io,
        cwd,
        &.{ "merge-base", "--is-ancestor", before.base_id(), now.base_id() },
    ) != null;
    return .{ .changed = !ancestor or now.hash != before.hash, .now = now };
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The output of one git command in `cwd`; null when it fails, does not start or takes too long.
fn git(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    args: []const []const u8,
) error{OutOfMemory}!?[]const u8 {
    var argv: [GIT_ARGS_MAX][]const u8 = undefined;
    const head = [_][]const u8{ "git", "-C", cwd };
    assert(head.len + args.len <= GIT_ARGS_MAX);
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(
        GIT_TIMEOUT_MS,
    ), .clock = .awake } };
    const result = std.process.run(arena, io, .{
        .argv = argv[0 .. head.len + args.len],
        .stdout_limit = .limited(GIT_OUTPUT_MAX),
        .stderr_limit = .limited(GIT_OUTPUT_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (result.term.success()) result.stdout else null;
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
        while (seen < SCAN_ENTRIES_MAX) {
            const entry = (entries.next(io) catch break) orelse break;
            seen += 1;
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

const testing = std.testing;

fn run_git(io: Io, cwd: []const u8, args: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(
        arena_state.allocator(),
        &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false" },
    );
    try argv.appendSlice(arena_state.allocator(), args);
    if (try git(arena_state.allocator(), io, cwd, argv.items) == null) return error.GitFailed;
}

test "tree print: a shell change, a new file and a removal change the git print; a commit does not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    const first = try of(testing.allocator, io, cwd, .{});
    try testing.expect(first.git);
    try testing.expect(first.base_len > 0);
    try testing.expect(!(try changed(testing.allocator, io, cwd, first)).changed);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two" });
    try testing.expect((try changed(testing.allocator, io, cwd, first)).changed);
    const second = try of(testing.allocator, io, cwd, first);
    // A commit of the change: the print against the same base stays.
    try run_git(io, cwd, &.{ "commit", "-q", "-a", "-m", "b" });
    try testing.expect(!(try changed(testing.allocator, io, cwd, second)).changed);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "new" });
    try testing.expect((try changed(testing.allocator, io, cwd, second)).changed);
    const third = try of(testing.allocator, io, cwd, second);
    try tmp.dir.deleteFile(io, "a.txt");
    try testing.expect((try changed(testing.allocator, io, cwd, third)).changed);
}

test "tree print: an unchanged check gives the fresh print while HEAD stays; a commit gives none" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    // No commit yet: no base on either side.
    const empty = try of(testing.allocator, io, cwd, .{});
    const unborn = try changed(testing.allocator, io, cwd, empty);
    try testing.expect(!unborn.changed);
    try testing.expectEqual(empty, unborn.now.?);
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    const first = try of(testing.allocator, io, cwd, .{});
    const same = try changed(testing.allocator, io, cwd, first);
    try testing.expect(!same.changed);
    try testing.expectEqual(first, same.now.?);
    // A change: the check's second print is the fresh one.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two" });
    const edited = try changed(testing.allocator, io, cwd, first);
    try testing.expect(edited.changed);
    try testing.expectEqual(try of(testing.allocator, io, cwd, .{}), edited.now.?);
    // A commit of the change: the same print against the old base, but a fresh print has the
    // new HEAD as its base.
    const second = try of(testing.allocator, io, cwd, first);
    try run_git(io, cwd, &.{ "commit", "-q", "-a", "-m", "b" });
    const committed = try changed(testing.allocator, io, cwd, second);
    try testing.expect(!committed.changed);
    try testing.expectEqual(null, committed.now);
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
