//! /btw through a real host: ⌘N forks the open session into a side session and shows it;
//! ⌘N again and ⌘⇧T show the same one; "/btw question" asks it there.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const client_file = @import("ymir_client");
const App = @import("app.zig").App;
const link = @import("link.zig");
const testing = std.testing;
const Testing = ymui.testing.Testing;

const MAC = builtin.os.tag == .macos;
const CMD: ymui.event.Modifiers = .{ .super = MAC, .ctrl = !MAC };
const CMD_SHIFT: ymui.event.Modifiers = .{ .super = MAC, .ctrl = !MAC, .shift = true };
const REPLY = "SideReply";

fn press(
    t: *Testing,
    ctx: *ymui.Context,
    app: *App,
    char: u21,
    mods: ymui.event.Modifiers,
) !void {
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = char, .mods = mods } });
    _ = try t.settle(ctx, app);
}

fn finish_turn(app: *App, client: *client_file.Client, arena: std.mem.Allocator) !void {
    const messages_max = 20_000;
    for (0..messages_max) |_| {
        const message = try client.next_message(arena);
        _ = try link.apply(app, arena, message);
        if (message == .event and message.event.type == .@"turn.completed") return;
    }
    return error.TurnDidNotFinish;
}

// reference: src/gui/app_btw.odin:44 (btw_open: the side of the session on screen, else a new
// copy, session/fork side "btw"; reopen its last), src/gui/app_input.odin:288 (K_N with Cmd: btw,
// K_T with Cmd+Shift: btw_reopen), src/gui/main.odin:891 (the "/btw question" send).
test "btw: Cmd+N forks a side session out of the list; Cmd+N and Cmd+Shift+T show it again" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: client_file.fixture.Fixture = .{};
    defer host.stop(io);
    try host.start(gpa, io, &.{ "--text", REPLY });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "btw-test",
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

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1440, .height = 900 }, 1));
    defer t.deinit();
    // No session yet: /btw needs one.
    app.composer.set_text("/btw too early");
    app.intent = .{ .submit = .queue };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(
        "/btw starts after the session's first message",
        app.composer.notice(),
    );
    app.composer.clear_notice();
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(1, app.session_count());
    const parent = try arena.dupe(u8, app.session_id(0));
    try link.open(&app, &client, arena, parent);
    _ = try t.settle(ctx, &app);

    try press(&t, ctx, &app, 'n', CMD);
    try link.perform(&app, &client, arena, project);
    const side = try arena.dupe(u8, app.current().?);
    try testing.expect(!std.mem.eql(u8, parent, side));
    try testing.expect(std.mem.startsWith(u8, side, "b_"));
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(1, app.session_count());
    // On the side session, Cmd+N shows it, no second copy.
    _ = try t.settle(ctx, &app);
    try press(&t, ctx, &app, 'n', CMD);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(side, app.current().?);
    try link.open(&app, &client, arena, parent);
    _ = try t.settle(ctx, &app);
    try press(&t, ctx, &app, 't', CMD_SHIFT);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(side, app.current().?);
    // "/btw question" from the session asks it on its side session.
    try link.open(&app, &client, arena, parent);
    app.composer.set_text("/btw  is it tested?\n");
    app.intent = .{ .submit = .queue };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(side, app.current().?);
    try testing.expectEqualStrings("", app.composer.text());
    try finish_turn(&app, &client, arena);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "is it tested?") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), REPLY) != null);
}
