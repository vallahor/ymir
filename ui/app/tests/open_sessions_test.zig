//! Many open sessions through a real host: a session left for another one goes on in the
//! background; its subscription stays and its sidebar row follows its turns.

const std = @import("std");
const builtin = @import("builtin");
const client_file = @import("ymir_client");
const App = @import("../app.zig").App;
const link = @import("../services/link.zig");
const testing = std.testing;

const REPLY = "BackgroundReply";

// reference: src/gui/app_sessions_test.odin:50 (test_bg_session_gets_its_own_events: a session
// in the background gets its own turn.started and its row turns Running), src/gui/app_sessions.odin
// :251 (show_open: the session shown until now goes on in the background).
test "many sessions: a session in the background stays subscribed; its row follows its turns" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: client_file.fixture.Fixture = .{};
    defer host.stop(io);
    try host.start(gpa, io, &.{ "--text", REPLY });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "open-sessions-test",
        .timeout_ms = client_file.fixture.TIMEOUT_MS,
    });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(host.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };
    _ = try client.call(arena, .@"session/create", .{ .project = project.id });
    _ = try client.call(arena, .@"session/create", .{ .project = project.id });

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(2, app.session_count());
    const first = try arena.dupe(u8, app.session_id(0));
    const second = try arena.dupe(u8, app.session_id(1));
    try link.open(&app, &client, arena, first);
    try link.open(&app, &client, arena, second);
    try testing.expectEqualStrings(second, app.current().?);
    try testing.expect(client.delivered_seq(first) != null);

    // A turn of the session in the background: its row turns Running, then idle again.
    _ = try client.call(arena, .@"turn/start", .{
        .session = first,
        .input = .{ .text = "go on" },
    });
    const index = app.find_session(first).?;
    var running = false;
    const messages_max = 20_000;
    const done = for (0..messages_max) |_| {
        const message = try client.next_message(arena);
        _ = try link.apply(&app, arena, message);
        if (message != .event) continue;
        if (!std.mem.eql(u8, message.event.session, first)) continue;
        switch (message.event.type) {
            .@"turn.started" => {
                try testing.expectEqual(.running, app.session_status(index));
                running = true;
            },
            .@"turn.completed" => break true,
            else => {},
        }
    } else false;
    try testing.expect(done);
    try testing.expect(running);
    try testing.expectEqual(.idle, app.session_status(index));
    try testing.expectEqualStrings(second, app.current().?);
}

// reference: src/gui/app_release_test.odin:9 (open sessions beyond the RELEASE_KEEP most
// recently viewed let go of what they hold), src/gui/app_sessions.odin:298 (RELEASE_KEEP = 8).
test "many sessions: a session pushed out of the eight most recent views lets its subscription go" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: client_file.fixture.Fixture = .{};
    defer host.stop(io);
    try host.start(gpa, io, &.{ "--text", REPLY });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "open-sessions-keep-test",
        .timeout_ms = client_file.fixture.TIMEOUT_MS,
    });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(host.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };
    const keep = @import("../state/session_views.zig").RELEASE_KEEP;
    for (0..keep + 1) |_| {
        _ = try client.call(arena, .@"session/create", .{ .project = project.id });
    }
    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(keep + 1, app.session_count());
    var ids: [keep + 1][]const u8 = undefined;
    for (&ids, 0..) |*id, index| id.* = try arena.dupe(u8, app.session_id(@intCast(index)));
    for (ids[0..keep]) |id| try link.open(&app, &client, arena, id);
    for (ids[0..keep]) |id| try testing.expect(client.delivered_seq(id) != null);
    try link.open(&app, &client, arena, ids[keep]);
    try testing.expectEqual(null, client.delivered_seq(ids[0]));
    for (ids[1..]) |id| try testing.expect(client.delivered_seq(id) != null);
}
