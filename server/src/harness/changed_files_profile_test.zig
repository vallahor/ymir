const std = @import("std");
const ChangedFiles = @import("changed_files.zig");
const testing = std.testing;
const io = testing.io;
const INDEX_BYTES_MAX = 1 << 20;

fn git(arena: std.mem.Allocator, root: []const u8, args: []const []const u8) !void {
    const cmd = try std.mem.concat(arena, []const u8, &.{
        &.{ "git", "-C", root },
        &.{ "-c", "user.name=t", "-c", "user.email=t@t" },
        &.{ "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null" },
        args,
    });
    const result = try std.process.run(arena, io, .{
        .argv = cmd,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    try testing.expect(result.term.success());
}

fn paths(
    changed: *ChangedFiles,
    arena: std.mem.Allocator,
    root: []const u8,
    expected: []const []const u8,
) !void {
    const got = try changed.since(arena, root, .{ .nanoseconds = 0 });
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |want, actual| try testing.expectEqualStrings(want, actual);
}

test "harness changed files: linked worktree stage, rename, index replacement and failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool: std.heap.ArenaAllocator = .init(testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    try tmp.dir.createDir(io, "main", .default_dir);
    const main = try tmp.dir.realPathFileAlloc(io, "main", arena);
    try git(arena, main, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/old", .data = "tracked" });
    try git(arena, main, &.{ "add", "old" });
    try git(arena, main, &.{ "commit", "-qm", "initial" });
    try git(arena, main, &.{ "worktree", "add", "-q", "--detach", "../linked" });
    const linked = try tmp.dir.realPathFileAlloc(io, "linked", arena);
    var changed = ChangedFiles.init(testing.allocator, io);
    defer changed.deinit();
    try paths(&changed, arena, linked, &.{});
    try git(arena, linked, &.{ "mv", "old", "renamed" });
    try tmp.dir.createDirPath(io, "linked/sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/sub/deep/added", .data = "new" });
    const index = "main/.git/worktrees/linked/index";
    const config = "main/.git/config";
    const before = try tmp.dir.readFileAlloc(io, index, arena, .limited(INDEX_BYTES_MAX));
    const settings = try tmp.dir.readFileAlloc(io, config, arena, .limited(INDEX_BYTES_MAX));
    try paths(&changed, arena, linked, &.{ "renamed", "sub/deep/added" });
    try paths(&changed, arena, main, &.{});
    try testing.expectEqualSlices(u8, before, try tmp.dir.readFileAlloc(
        io,
        index,
        arena,
        .limited(INDEX_BYTES_MAX),
    ));
    try testing.expectEqualSlices(u8, settings, try tmp.dir.readFileAlloc(
        io,
        config,
        arena,
        .limited(INDEX_BYTES_MAX),
    ));
    // A reset replaces the linked index. The old name is now an unstaged deletion.
    try git(arena, linked, &.{ "reset", "-q", "HEAD" });
    try paths(&changed, arena, linked, &.{ "old", "renamed", "sub/deep/added" });
    // An unreadable index must not serve the last successful status.
    try tmp.dir.writeFile(io, .{ .sub_path = index, .data = "bad index" });
    try paths(&changed, arena, linked, &.{});
}

test "harness changed files: linked worktree warm calls see nested files and a stage" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool: std.heap.ArenaAllocator = .init(testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    try tmp.dir.createDir(io, "main", .default_dir);
    const main = try tmp.dir.realPathFileAlloc(io, "main", arena);
    try git(arena, main, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/old", .data = "tracked" });
    try git(arena, main, &.{ "add", "old" });
    try git(arena, main, &.{ "commit", "-qm", "initial" });
    try git(arena, main, &.{ "worktree", "add", "-q", "--detach", "../linked" });
    const linked = try tmp.dir.realPathFileAlloc(io, "linked", arena);
    var changed = ChangedFiles.init(testing.allocator, io);
    defer changed.deinit();
    try paths(&changed, arena, linked, &.{});
    try paths(&changed, arena, linked, &.{});
    try tmp.dir.createDirPath(io, "linked/a/b/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/a/b/new", .data = "new" });
    try paths(&changed, arena, linked, &.{"a/b/new"});
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/a/b/c/more", .data = "more" });
    try paths(&changed, arena, linked, &.{ "a/b/c/more", "a/b/new" });
    try git(arena, linked, &.{ "add", "a/b/new" });
    try paths(&changed, arena, linked, &.{ "a/b/c/more", "a/b/new" });
    // The untracked cache stays out of the linked worktree's real index.
    const index = try tmp.dir.readFileAlloc(
        io,
        "main/.git/worktrees/linked/index",
        arena,
        .limited(INDEX_BYTES_MAX),
    );
    try testing.expect(std.mem.find(u8, index, "UNTR") == null);
}
