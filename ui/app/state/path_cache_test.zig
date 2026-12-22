//! The cache of `x-ymir/fs/exists` answers: one batch per frame, answers kept until the
//! session changes, and the link's call against a real host.

const std = @import("std");
const builtin = @import("builtin");
const ymir_client = @import("ymir_client");
const PathCache = @import("PathCache.zig");
const App = @import("../app.zig").App;
const link = @import("../services/link.zig");

const testing = std.testing;
const gpa = testing.allocator;

// reference: src/gui/app_markdown_test.odin:11 (the cache keeps its own copy of a path, not
// one in the frame's memory); the batch and the session reset follow the user decision.
test "path cache: a path is asked once, answered, and kept until the session changes" {
    var cache: PathCache = .{};
    defer cache.deinit(gpa);
    var frame: std.heap.ArenaAllocator = .init(gpa);
    defer frame.deinit();
    const path_text = try frame.allocator().dupe(u8, "src/table_path_test.odin");
    try testing.expect(!try cache.exists(gpa, "s1", path_text));
    try testing.expect(!try cache.exists(gpa, "s1", path_text));
    _ = frame.reset(.free_all);
    _ = try frame.allocator().alloc(u8, 4096); // the frame's memory, used again
    var call: std.heap.ArenaAllocator = .init(gpa);
    defer call.deinit();
    const batch = try cache.take_batch(call.allocator());
    try testing.expectEqual(1, batch.len);
    try testing.expectEqualStrings("src/table_path_test.odin", batch[0]);
    try testing.expectEqual(0, (try cache.take_batch(call.allocator())).len);
    try cache.receive(gpa, &.{.{
        .path = "src/table_path_test.odin",
        .exists = true,
        .abs = "/tmp/src/table_path_test.odin",
    }});
    try testing.expect(cache.take_changed());
    try testing.expect(!cache.take_changed());
    try testing.expect(try cache.exists(gpa, "s1", "src/table_path_test.odin"));
    try testing.expectEqualStrings(
        "/tmp/src/table_path_test.odin",
        cache.abs("src/table_path_test.odin").?,
    );

    // A "no" answer, and an asked path that the reply leaves out: both are missing.
    try testing.expect(!try cache.exists(gpa, "s1", "gone.txt"));
    try testing.expect(!try cache.exists(gpa, "s1", "left.txt"));
    try testing.expectEqual(2, (try cache.take_batch(call.allocator())).len);
    try cache.receive(gpa, &.{.{ .path = "gone.txt", .exists = false }});
    try testing.expect(!try cache.exists(gpa, "s1", "gone.txt"));
    try testing.expect(!try cache.exists(gpa, "s1", "left.txt"));
    try testing.expect(cache.abs("gone.txt") == null);
    try testing.expectEqual(0, (try cache.take_batch(call.allocator())).len);

    // A turn end forgets the "no" answers only.
    cache.forget_misses();
    try testing.expect(!try cache.exists(gpa, "s1", "gone.txt"));
    const again = try cache.take_batch(call.allocator());
    try testing.expectEqual(1, again.len);
    try testing.expectEqualStrings("gone.txt", again[0]);
    try testing.expect(try cache.exists(gpa, "s1", "src/table_path_test.odin"));
    cache.refuse_asked();

    // Another session forgets every answer; no session asks nothing.
    try testing.expect(!try cache.exists(gpa, "s2", "src/table_path_test.odin"));
    try testing.expect(cache.abs("src/table_path_test.odin") == null);
    try testing.expect(!try cache.exists(gpa, null, "a.txt"));
    try testing.expectEqual(0, (try cache.take_batch(call.allocator())).len);
}

// no reference test: git grep -n 'md_exists' a0301b53d -- src/gui/*_test.odin has no batch
// case; 256 is the limit of x-ymir/fs/exists (server/src/runner/runner.zig FS_EXISTS_PATHS_MAX).
test "path cache: a batch holds at most 256 paths; the rest go in the next one" {
    var cache: PathCache = .{};
    defer cache.deinit(gpa);
    var call: std.heap.ArenaAllocator = .init(gpa);
    defer call.deinit();
    var name: [16]u8 = undefined;
    for (0..300) |index| {
        const path = try std.mem.print(&name, "p{d}.txt", .{index});
        try testing.expect(!try cache.exists(gpa, "s1", path));
    }
    try testing.expectEqual(256, (try cache.take_batch(call.allocator())).len);
    cache.refuse_asked();
    try testing.expectEqual(44, (try cache.take_batch(call.allocator())).len);
    try testing.expectEqual(0, (try cache.take_batch(call.allocator())).len);
}

// no reference test: the reference checks os.is_file on its own disk (app_markdown.odin:925);
// the wire call is new (user decision 2026-11-30, x-ymir/fs/exists).
test "path cache: the link asks the host in one batch and keeps its answers" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var project = try std.Io.Dir.openDirAbsolute(io, fixture.project(), .{});
    defer project.close(io);
    try project.writeFile(io, .{ .sub_path = "a.txt", .data = "a" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project_real = try project.realPathFileAlloc(io, ".", arena);
    var client: ymir_client.Client = try .init(gpa, io, .{
        .name = "path-cache-test",
        .timeout_ms = ymir_client.fixture.TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project_id = hello.host.?.projects[0].id;
    const created = try client.call(arena, .@"session/create", .{ .project = project_id });
    const session = created.session.id;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current(session);
    for ([_][]const u8{ "a.txt", "missing.txt", "../outside.txt" }) |path| {
        try testing.expect(!try app.paths.exists(gpa, session, path));
    }
    try link.paths_exist(&app, &client, arena, app.current());
    var tries: usize = 0;
    while (client.has_async(.fs_exists) and tries < 200) : (tries += 1) {
        _ = try link.drain_async(&app, &client, arena, .{ .id = project_id });
        if (client.has_async(.fs_exists)) {
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
    try testing.expect(!client.has_async(.fs_exists));
    try testing.expect(app.paths.take_changed());
    try testing.expect(try app.paths.exists(gpa, session, "a.txt"));
    const abs = try std.fs.path.join(arena, &.{ project_real, "a.txt" });
    try testing.expectEqualStrings(abs, app.paths.abs("a.txt").?);
    try testing.expect(!try app.paths.exists(gpa, session, "missing.txt"));
    try testing.expect(!try app.paths.exists(gpa, session, "../outside.txt"));
    try testing.expect(app.paths.abs("../outside.txt") == null);
    // Nothing is left to ask: the next frame sends no call.
    try testing.expectEqual(0, (try app.paths.take_batch(arena)).len);
}
