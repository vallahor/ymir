const std = @import("std");
const ChangedFiles = @import("changed_files.zig");
const testing = std.testing;
const io = testing.io;
const INDEX_BYTES_MAX = 1 << 20;

fn git(arena: std.mem.Allocator, root: []const u8, args: []const []const u8) !void {
    const cmd = try std.mem.concat(arena, []const u8, &.{
        &.{ "-C", root },
        &.{ "-c", "user.name=t", "-c", "user.email=t@t" },
        &.{ "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null" },
        args,
    });
    const result = try @import("safe_root").run_git(arena, io, .{
        .args = cmd,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    try testing.expect(result.term.eql(.success));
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

fn plain_status_paths(arena: std.mem.Allocator, root: []const u8) ![]const []const u8 {
    const result = try @import("safe_root").run_git(arena, io, .{
        .args = &.{
            "-C",             root, "--no-optional-locks",   "status",
            "--porcelain=v1", "-z", "--untracked-files=all",
        },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    try testing.expect(result.term.eql(.success));
    var out: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    const raw = result.stdout;
    while (pos + 3 < raw.len) {
        const x = raw[pos];
        const y = raw[pos + 1];
        const path_end = std.mem.findScalarPos(u8, raw, pos + 3, 0) orelse break;
        const path = raw[pos + 3 .. path_end];
        pos = path_end + 1;
        if (x == 'R' or y == 'R' or x == 'C' or y == 'C') {
            if (std.mem.findScalarPos(u8, raw, pos, 0)) |old_end| pos = old_end + 1;
        }
        if (path.len > 0) try out.append(arena, path);
    }
    const less = struct {
        fn cmp(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    };
    std.mem.sort([]const u8, out.items, {}, less.cmp);
    return out.items;
}

test "harness changed files: parity vs plain status with ignored, worktree, and concurrent index" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool: std.heap.ArenaAllocator = .init(testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();

    try tmp.dir.createDir(io, "main", .default_dir);
    const main = try tmp.dir.realPathFileAlloc(io, "main", arena);
    try git(arena, main, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/.gitignore", .data = "*.ignored\nbuild/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/mod.txt", .data = "v1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/move_me.txt", .data = "mv\n" });
    try git(arena, main, &.{ "add", "." });
    try git(arena, main, &.{ "commit", "-qm", "init" });
    try git(arena, main, &.{ "worktree", "add", "-q", "--detach", "../wt" });
    const wt = try tmp.dir.realPathFileAlloc(io, "wt", arena);

    var changed = ChangedFiles.init(testing.allocator, io);
    defer changed.deinit();

    // Warm the private index on both main and linked worktree.
    try paths(&changed, arena, main, &.{});
    try paths(&changed, arena, wt, &.{});

    // Mix staged, modified, renamed, ignored, and nested untracked files in main.
    try tmp.dir.writeFile(io, .{ .sub_path = "main/mod.txt", .data = "v2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/staged.txt", .data = "s\n" });
    try git(arena, main, &.{ "add", "staged.txt" });
    try git(arena, main, &.{ "mv", "move_me.txt", "moved.txt" });
    try tmp.dir.createDirPath(io, "main/nested/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "main/nested/deep/untracked.txt", .data = "u\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/skip.ignored", .data = "ign\n" });
    try tmp.dir.createDirPath(io, "main/build");
    try tmp.dir.writeFile(io, .{ .sub_path = "main/build/out.o", .data = "obj\n" });

    const expected_main = try plain_status_paths(arena, main);
    try paths(&changed, arena, main, expected_main);
    try testing.expectEqualStrings("mod.txt", expected_main[0]);
    try testing.expectEqualStrings("moved.txt", expected_main[1]);
    try testing.expectEqualStrings("nested/deep/untracked.txt", expected_main[2]);
    try testing.expectEqualStrings("staged.txt", expected_main[3]);
    try testing.expectEqual(@as(usize, 4), expected_main.len);

    // Same parity check inside the linked worktree with ignored + nested untracked + staged.
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/mod.txt", .data = "wt-v2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/drop.ignored", .data = "ign\n" });
    try tmp.dir.createDirPath(io, "wt/sub/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/sub/x/new.txt", .data = "n\n" });
    const expected_wt = try plain_status_paths(arena, wt);
    try paths(&changed, arena, wt, expected_wt);

    // Concurrent real-index updates while another thread queries `changed.since(...)`.
    const ReaderCtx = struct {
        changed: *ChangedFiles,
        root: []const u8,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            var local_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer local_arena.deinit();
            for (0..6) |_| {
                _ = ctx.changed.since(
                    local_arena.allocator(),
                    ctx.root,
                    .{ .nanoseconds = 0 },
                ) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                _ = local_arena.reset(.retain_capacity);
            }
        }
    };
    var reader_ctx: ReaderCtx = .{ .changed = &changed, .root = main };
    const thread = try std.Thread.spawn(.{}, ReaderCtx.run, .{&reader_ctx});
    for (0..4) |i| {
        const name = try std.fmt.allocPrint(arena, "concurrent_{d}.txt", .{i});
        const sub = try std.fmt.allocPrint(arena, "main/{s}", .{name});
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "c\n" });
        try git(arena, main, &.{ "add", name });
    }
    thread.join();
    try testing.expect(!reader_ctx.failed.load(.acquire));

    // After concurrent updates settle, private index output matches plain status identically
    // and the real index still contains no UNTR extension written by our checks.
    const expected_final = try plain_status_paths(arena, main);
    try paths(&changed, arena, main, expected_final);
    const real_index = try tmp.dir.readFileAlloc(
        io,
        "main/.git/index",
        arena,
        .limited(INDEX_BYTES_MAX),
    );
    try testing.expect(std.mem.find(u8, real_index, "UNTR") == null);
}
