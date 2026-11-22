//! The app against a real host (`ymir_client.fixture`): `n` in the sidebar makes a session
//! through the wire, a scripted turn of the fake provider runs, and the timeline frame shows
//! the user message, the tool call and the agent's text with its code block.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const link = @import("link.zig");
const status_file = @import("status.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Client = ymir_client.Client;
const Fixture = ymir_client.fixture.Fixture;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
const App = app_file.App;

const TIMEOUT_MS = ymir_client.fixture.TIMEOUT_MS;
/// The messages the test reads before it gives up on the turn's end.
const MESSAGES_MAX: u32 = 20_000;

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("testdata/" ++ name), actual);
}

test "app: a real host: n makes a session, a turn shows in the timeline" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--tool", "echo hi", "--text", "Done:\n```\nhi\n```" });

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project = hello.host.?.projects[0].id;

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(0, app.session_count());

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(120, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqual(1, app.session_count());
    try testing.expect(app.is_current(0));
    const session = app.current().?;

    _ = try client.call(arena, .@"turn/start", .{ .session = session, .input = .{ .text = "hello" } });
    var ended = false;
    for (0..MESSAGES_MAX) |_| {
        const message = try client.next_message(arena);
        try testing.expect(try link.apply(&app, arena, message) != .resync);
        switch (message) {
            .event => |event| if (event.type == .@"turn.completed") {
                ended = true;
                break;
            },
            .request, .unknown => {},
        }
    }
    try testing.expect(ended);
    try testing.expectEqual(@as(?wire.TurnStatus, .completed), app.timeline.turn_status);

    // The host lists the session it made, idle after its turn.
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(1, app.session_count());
    try testing.expectEqualStrings(session, app.session_id(0));
    try testing.expectEqual(wire.SessionStatus.idle, app.session_status(0));
    try testing.expect(app.is_current(0));

    // A narrow frame: the timeline takes the whole width, and its frame has no random id.
    t.frame_metrics = .cells(80, 16);
    _ = try t.settle(ctx, &app);
    try expect_golden("host_timeline_cells.txt", t.recorded());
}

test "app: a real host: the prompt takes keys after a click, after a send and after a new session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    {
        var dir = try std.Io.Dir.cwd().openDir(io, fixture.project(), .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const a = 1;\n" });
        try dir.writeFile(io, .{ .sub_path = "b.py", .data = "a = 1\n" });
    }

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project = hello.host.?.projects[0].id;

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    // A click on the prompt gives it the keys.
    try t.click_tag(ctx, "prompt");
    try t.write_text("oi");
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("oi", app.composer.text());

    // Enter sends: with no open session the app makes one. The prompt keeps the keys.
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    // The project's missing grammars show a notice; the prompt keeps the keys.
    try testing.expect(app.grammars.notice());
    try testing.expect(app.current() != null);
    try testing.expectEqualStrings("", app.composer.text());
    try t.write_text("next");
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("next", app.composer.text());

    // The turn's reply fills the timeline; a click on the prompt keeps the keys there.
    var ended = false;
    for (0..MESSAGES_MAX) |_| {
        const message = try client.next_message(arena);
        _ = try link.apply(&app, arena, message);
        switch (message) {
            .event => |event| if (event.type == .@"turn.completed") {
                ended = true;
                break;
            },
            .request, .unknown => {},
        }
    }
    try testing.expect(ended);
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "prompt");
    try t.write_text("!");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Pane.composer, app.focus);
    try testing.expectEqualStrings("next!", app.composer.text());
}

test "app: a real host keeps the grammar card's never for the project" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project = hello.host.?.projects[0].id;
    const created = try client.call(arena, .@"session/create", .{ .project = project });
    const session = created.session.id;
    const keys = [_][]const u8{link.GRAMMAR_OFFER_KEY};
    const before =
        try client.call(arena, .@"settings/read", .{ .session = session, .keys = &keys });
    try testing.expect(!link.offer_never(before.settings));

    _ = client.call(arena, .@"settings/write", link.never_params(session)) catch |err| {
        std.debug.print("settings/write: {s}\n", .{client.last_error.message()});
        return err;
    };
    const after = try client.call(arena, .@"settings/read", .{ .session = session, .keys = &keys });
    try testing.expect(link.offer_never(after.settings));
}

test "app: settings/schema of a real host has every key of the status settings, with its type" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project = hello.host.?.projects[0].id;
    const created = try client.call(arena, .@"session/create", .{ .project = project });
    const schema = try client.call(arena, .@"settings/schema", .{ .session = created.session.id });

    for (status_file.SETTINGS) |setting| {
        var found: ?wire.SettingSchema = null;
        for (schema.settings) |entry| {
            if (std.mem.eql(u8, entry.key, setting.key)) found = entry;
        }
        const entry = found orelse {
            std.debug.print("settings/schema has no key {s}\n", .{setting.key});
            return error.TestUnexpectedResult;
        };
        const wanted: wire.SettingType = switch (setting.type) {
            .string => .string,
            .boolean => .boolean,
        };
        try testing.expectEqual(wanted, entry.type);
        // The palette writes at the session layer.
        try testing.expect(std.mem.findScalar(wire.SettingLayer, entry.scopes, .session) != null);
    }
}
