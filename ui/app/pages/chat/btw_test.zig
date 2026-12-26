//! /btw through a real host: ⌘N forks the open session into a side session and shows it;
//! ⌘N again and ⌘⇧T show the same one; "/btw question" asks it there.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const client_file = @import("ymir_client");
const App = @import("../../app.zig").App;
const link = @import("../../services/link.zig");
const testing = std.testing;
const Testing = titan.testing.Testing;

const MAC = builtin.os.tag == .macos;
const CMD: titan.event.Modifiers = .{ .super = MAC, .ctrl = !MAC };
const CMD_SHIFT: titan.event.Modifiers = .{ .super = MAC, .ctrl = !MAC, .shift = true };
const REPLY = "SideReply";

fn press(
    t: *Testing,
    ctx: *titan.Context,
    app: *App,
    char: u21,
    mods: titan.event.Modifiers,
) !void {
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = char, .mods = mods } });
    _ = try t.settle(ctx, app);
}

fn finish_turn(app: *App, client: *client_file.Client, arena: std.mem.Allocator) !void {
    const messages_max = 20_000;
    for (0..messages_max) |_| {
        const message = try client.next_message(arena);
        _ = try link.apply(app, arena, message);
        if (message == .event and message.event.type == .@"turn.completed") {
            _ = try link.read_connected(app, client, arena, .{ .id = "" });
            return;
        }
    }
    return error.TurnDidNotFinish;
}
/// The frames of a `/btw` close until its parent shows; the host can still end the side.
fn close_side(
    app: *App,
    client: *client_file.Client,
    arena: std.mem.Allocator,
    project: link.Project,
) !void {
    try link.perform(app, client, arena, project);
    if (app.opening == null) return;
    try @import("../../services/link_test.zig").settle_open_in(app, client, arena, project);
    try link.perform(app, client, arena, project);
}

/// The frames until the host answered the end of a closed `/btw`.
fn settle_side_end(
    app: *App,
    client: *client_file.Client,
    arena: std.mem.Allocator,
    project: link.Project,
) !void {
    const frames_max = 20_000;
    for (0..frames_max) |_| {
        if (!client.has_async(.side_trash) and !client.has_async(.side_close)) return;
        const handle = link.wait_handle(app, client) orelse return error.NotConnected;
        _ = try client_file.Wake.wait_ready(handle, client_file.fixture.TIMEOUT_MS);
        _ = try link.read_connected(app, client, arena, project);
    }
    return error.SideDidNotEnd;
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
    const ctx = try titan.Context.create(gpa, .{});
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

test "btw: forked side session inherits parent model, thinking and mode without host default" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: client_file.fixture.Fixture = .{ .host_model = false };
    defer host.stop(io);
    try host.start(gpa, io, &.{ "--text", REPLY });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "btw-settings-test",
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
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1440, .height = 900 }, 1));
    defer t.deinit();

    try link.load_sessions(&app, &client, arena, project);
    const parent = try arena.dupe(u8, app.session_id(0));
    try link.open(&app, &client, arena, parent);
    // Write session-scoped model, thinking and access mode on the parent.
    var values: std.json.ObjectMap = .empty;
    try values.put(arena, "model", .{ .string = "fake/m" });
    try values.put(arena, "thinking", .{ .string = "high" });
    try values.put(arena, "mode", .{ .string = "ask" });
    try values.put(arena, "policy_enabled", .{ .string = "on" });
    _ = try client.call(arena, .@"settings/write", .{
        .session = parent,
        .scope = .session,
        .values = .{ .object = values },
    });
    try link.open(&app, &client, arena, parent);
    try testing.expectEqualStrings("fake/m", app.status.model());
    try testing.expectEqual(.high, app.status.thinking_level());
    try testing.expect(std.mem.startsWith(u8, app.status.access_label(), "Ask"));

    // "/btw question" forks with the parent's model, thinking and mode and gets the reply.
    _ = try t.settle(ctx, &app);
    app.composer.set_text("/btw  does fork keep model?\n");
    app.intent = .{ .submit = .queue };
    try link.perform(&app, &client, arena, project);
    const side = try arena.dupe(u8, app.current().?);
    try testing.expect(std.mem.startsWith(u8, side, "b_"));
    try testing.expectEqualStrings("fake/m", app.status.model());
    try testing.expectEqual(.high, app.status.thinking_level());
    try testing.expect(std.mem.startsWith(u8, app.status.access_label(), "Ask"));
    try finish_turn(&app, &client, arena);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "No model is set.") == null);
    try testing.expect(std.mem.find(u8, t.recorded(), "does fork keep model?") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), REPLY) != null);
}

test "btw: center tab lifecycle, Ctrl+Tab, unused drop and Cmd+Shift+T reopen" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: client_file.fixture.Fixture = .{};
    defer host.stop(io);
    try host.start(gpa, io, &.{ "--text", REPLY });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "btw-tab-test",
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
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1440, .height = 900 }, 1));
    defer t.deinit();

    try link.load_sessions(&app, &client, arena, project);
    const parent = try arena.dupe(u8, app.session_id(0));
    try link.open(&app, &client, arena, parent);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("main_tab") == null);
    try testing.expect(ctx.find_tag("btw_tab") == null);
    try testing.expect(app.is_current(0));

    // Cmd+N opens /btw as a closable center tab next to Main; sidebar keeps parent row current.
    try press(&t, ctx, &app, 'n', CMD);
    try link.perform(&app, &client, arena, project);
    const unused_side = try arena.dupe(u8, app.current().?);
    try testing.expect(std.mem.startsWith(u8, unused_side, "b_"));
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("main_tab") != null);
    try testing.expect(ctx.find_tag("btw_tab") != null);
    try testing.expect(ctx.find_tag("btw_close") != null);
    try testing.expect(app.is_current(0));
    try testing.expectEqual(1, app.session_count());

    // Hovering /btw tab shows Odin's btw_tip (may wrap across tooltip lines) after hover delay.
    try t.move_to(ctx, "btw_tab");
    _ = try t.settle(ctx, &app);
    t.clock_ms += 500;
    _ = try t.settle(ctx, &app);
    var tip_joined: std.ArrayList(u8) = .empty;
    defer tip_joined.deinit(gpa);
    for (ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        if (tip_joined.items.len > 0) try tip_joined.append(gpa, ' ');
        try tip_joined.appendSlice(gpa, ctx.event_text(cmd.kind.text.text));
    }
    try testing.expectEqualStrings(@import("Btw.zig").TEXT_TIP, tip_joined.items);

    // Clicking Main tab returns to parent while keeping the /btw tab visible.
    try t.click_tag(ctx, "main_tab");
    _ = try t.settle(ctx, &app);
    try close_side(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("btw_tab") != null);
    try testing.expect(app.is_current(0));

    // Ctrl+Tab walks Main -> /btw -> subagent -> Main, and Ctrl+Shift+Tab walks backward.
    try app.update_subagent(.{ .session = "w_tab", .state = "running" });
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try t.press_key(.tab, .{ .ctrl = true });
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(unused_side, app.current().?);
    try testing.expectEqual(null, app.active_subagent_tab());
    _ = try t.settle(ctx, &app);
    try t.press_key(.tab, .{ .ctrl = true });
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqual(@as(?u32, 0), app.active_subagent_tab());
    _ = try t.settle(ctx, &app);
    try t.press_key(.tab, .{ .ctrl = true });
    _ = try t.settle(ctx, &app);
    try close_side(&app, &client, arena, project);
    while (app.open_details != null or client.has_async(.subagents_list)) {
        try link.perform(&app, &client, arena, project);
        if (client.has_async(.subagents_list)) {
            const handle = link.wait_handle(&app, &client) orelse return error.NotConnected;
            _ = try client_file.Wake.wait_ready(handle, client_file.fixture.TIMEOUT_MS);
            _ = try link.read_connected(&app, &client, arena, project);
        }
    }
    try testing.expectEqualStrings(parent, app.current().?);
    try testing.expectEqual(null, app.active_subagent_tab());
    // Re-add the synthetic subagent (not on the host) after open(parent) refreshed subagents/list.
    try app.update_subagent(.{ .session = "w_tab", .state = "running" });
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try t.press_key(.tab, .{ .ctrl = true, .shift = true });
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqual(@as(?u32, 0), app.active_subagent_tab());
    _ = try t.settle(ctx, &app);
    try t.press_key(.tab, .{ .ctrl = true, .shift = true });
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(unused_side, app.current().?);
    try testing.expectEqual(null, app.active_subagent_tab());

    // Closing an unused /btw tab returns to Main, hides the tab, and deletes the unused copy.
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "btw_close");
    _ = try t.settle(ctx, &app);
    try close_side(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("btw_tab") == null);
    try settle_side_end(&app, &client, arena, project);
    const unused_dir = try std.fs.path.join(
        arena,
        &.{ host.project(), ".ymir", "local", "sessions", unused_side },
    );
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, unused_dir, .{}));

    // A used /btw (sent via "/btw question") stays on disk after Cmd+W and Cmd+Shift+T reopens it.
    app.composer.set_text("/btw  keep my history\n");
    app.intent = .{ .submit = .queue };
    try link.perform(&app, &client, arena, project);
    const used_side = try arena.dupe(u8, app.current().?);
    try testing.expect(!std.mem.eql(u8, unused_side, used_side));
    try finish_turn(&app, &client, arena);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("btw_tab") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), REPLY) != null);

    // Cmd+W closes the active /btw tab back to Main; Cmd+W on Main does not close Main.
    try press(&t, ctx, &app, 'w', CMD);
    try close_side(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("btw_tab") == null);
    try press(&t, ctx, &app, 'w', CMD);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);

    // Cmd+Shift+T reopens the last used /btw with its history and restores the /btw tab.
    try press(&t, ctx, &app, 't', CMD_SHIFT);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(used_side, app.current().?);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("btw_tab") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "keep my history") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), REPLY) != null);

    // Slash menu "/btw": selecting it inserts "/btw ", submitting opens/switches to the /btw tab.
    try t.click_tag(ctx, "main_tab");
    _ = try t.settle(ctx, &app);
    try close_side(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    app.focus = .composer;
    try t.write_text("/bt");
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try t.press_key(.enter, .none);
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("/btw ", app.composer.text());
    try t.press_key(.enter, .none);
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(used_side, app.current().?);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("btw_tab") != null);
}

test "btw: sidebar shows last question; parent mode lowering lowers open side" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const status_file = @import("../../layouts/status/status.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var host: client_file.fixture.Fixture = .{};
    defer host.stop(io);
    try host.start(gpa, io, &.{ "--text", REPLY });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "btw-mode-test",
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
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1440, .height = 900 }, 1));
    defer t.deinit();

    try link.load_sessions(&app, &client, arena, project);
    const parent = try arena.dupe(u8, app.session_id(0));
    try link.open(&app, &client, arena, parent);
    // Start parent in Full access so its /btw inherits Full access.
    app.intent = .{ .write_setting = .{ .setting = .{
        .setting = status_file.MODE_SETTING,
        .value = @backingInt(status_file.Mode.full),
    } } };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings("full", app.status.value_name(status_file.MODE_SETTING).?);

    // Cmd+N opens /btw in parent's Full access mode; before any question it draws "/btw".
    try press(&t, ctx, &app, 'n', CMD);
    try link.perform(&app, &client, arena, project);
    const side = try arena.dupe(u8, app.current().?);
    try testing.expect(std.mem.startsWith(u8, side, "b_"));
    try testing.expectEqualStrings("full", app.status.value_name(status_file.MODE_SETTING).?);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"/btw\"") != null);

    // Asking a question in /btw shows "/btw: <first line>" in the sidebar.
    app.composer.set_text("what did you change?\nmore detail");
    app.intent = .{ .submit = .queue };
    try link.perform(&app, &client, arena, project);
    try finish_turn(&app, &client, arena);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"/btw: what did you change?\"") != null);

    // Lowering Main's mode lowers the open /btw too.
    app.intent = .btw_leave;
    try close_side(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);
    app.intent = .{ .write_setting = .{ .setting = .{
        .setting = status_file.MODE_SETTING,
        .value = @backingInt(status_file.Mode.ask),
    } } };
    try link.perform(&app, &client, arena, project);
    app.intent = .{ .btw = .side };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(side, app.current().?);
    try testing.expectEqualStrings("ask", app.status.value_name(status_file.MODE_SETTING).?);

    // Raising Main's mode leaves the open /btw in Ask.
    app.intent = .btw_leave;
    try close_side(&app, &client, arena, project);
    app.intent = .{ .write_setting = .{ .setting = .{
        .setting = status_file.MODE_SETTING,
        .value = @backingInt(status_file.Mode.full),
    } } };
    try link.perform(&app, &client, arena, project);
    app.intent = .{ .btw = .side };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings("ask", app.status.value_name(status_file.MODE_SETTING).?);

    // Closing with Cmd+W and reopening with Cmd+Shift+T resets /btw to parent's current mode.
    app.intent = .btw_close;
    try close_side(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);
    app.intent = .{ .btw = .reopen };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(side, app.current().?);
    try testing.expectEqualStrings("full", app.status.value_name(status_file.MODE_SETTING).?);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"/btw: what did you change?\"") != null);
}

test "btw: right pane + launcher opens /btw" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_main", .title = "Main work", .status = .idle }});
    try app.set_current("s_main");
    app.panels.hidden.set(.right, false);
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    try t.click_tag(ctx, "surf_plus");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("view_menu") != null);
    // Find "/btw" inside the open right-pane launcher and click it.
    const menu = ctx.box_of(ctx.find_tag("view_menu").?).?;
    // Click near the bottom row of view_menu where "/btw" is drawn.
    try t.click(.{ .x = menu.x + menu.width / 2, .y = menu.y + menu.height - 16 });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@import("../../app.zig").Intent{ .btw = .side }, app.intent);
    try testing.expectEqual(.composer, app.focus);
}

fn apply_json_event(
    app: *App,
    arena: std.mem.Allocator,
    json: []const u8,
) !client_file.timeline.Change {
    const ev = try std.json.parseFromSliceLeaky(
        client_file.wire.Event,
        arena,
        json,
        .{ .ignore_unknown_fields = true },
    );
    return link.apply(app, arena, .{ .event = ev });
}

test "btw: busy main stays isolated from /btw status, crumbs, stop target, and stopping_ms" {
    const sidebar = @import("../../layouts/sidebar/sidebar.zig");
    const Intent = @import("../../app.zig").Intent;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_main", .title = "Main work", .status = .running }});
    try app.set_current("s_main");
    try app.btw.set("s_main", "b_side");
    try app.set_current("b_side");

    // /btw is active and idle while main remains running.
    try testing.expect(app.btw_active());
    try testing.expect(app.is_current(0));
    try testing.expect(!app.is_active_session(0));
    try testing.expect(!app.turn_running());
    try testing.expect(app.turn_runs(0));
    try testing.expectEqual(client_file.wire.SessionStatus.running, app.session_status(0));
    try testing.expectEqual(client_file.wire.SessionStatus.idle, app.btw.status_of("s_main"));
    try testing.expectEqual(sidebar.RowStatus.running, sidebar.row_status(&app, 0));
    try testing.expectEqual(sidebar.RowStatus.idle, sidebar.btw_row_status(&app, 0));

    // Topbar keeps Main's title and renders a distinct /btw owner crumb.
    try testing.expectEqualStrings("Main work", app.header_title());
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("crumb_session") != null);
    try testing.expect(ctx.find_tag("crumb_owner") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Main work\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"/btw\"") != null);

    // Starting a turn in /btw marks /btw running without disturbing main.
    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":1,\"type\":\"turn.started\"," ++
            "\"data\":{\"id\":\"t_btw\",\"status\":\"running\"}}",
    );
    try testing.expect(app.turn_running());
    try testing.expect(app.turn_runs(0));
    try testing.expectEqual(sidebar.RowStatus.running, sidebar.row_status(&app, 0));
    try testing.expectEqual(sidebar.RowStatus.running, sidebar.btw_row_status(&app, 0));

    // Pressing Esc while focused in /btw sets only /btw's stopping_ms and asks .interrupt.
    t.clock_ms = 200;
    try t.press_key(.escape, .none);
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.interrupt, app.intent);
    try testing.expect(app.active_stopping_ms() != null);
    try testing.expect(app.btw.stopping_ms_of("b_side") != null);
    try testing.expectEqual(@as(?u64, null), app.stopping_ms);

    // Stopping the parent row via stop_turn(0) targets main (.stop_turn = 0), never /btw.
    app.intent = .none;
    app.stop_turn(0, 300);
    try testing.expectEqual(Intent{ .stop_turn = 0 }, app.intent);
    try testing.expect(app.btw.stopping_ms_of("b_side") != null);

    // Wire-level Stop routing: .interrupt sends b_side; .stop_turn(0) sends s_main.
    if (builtin.os.tag != .windows) {
        const FakeHost = @import("../../services/link_test.zig").FakeHost;
        const io = testing.io;
        var fake: FakeHost = try .init(io);
        defer fake.deinit(io);
        var client: client_file.Client = try .init(gpa, io, .{
            .name = "btw-stop-test",
            .timeout_ms = 10_000,
        });
        defer client.deinit();
        try client.connect(fake.path());
        var peer = try fake.server.accept(io);
        defer peer.close(io);
        var writer = peer.writer(io, &.{});
        try writer.interface.writeAll(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"cleared\":[],\"seq\":1}}\n" ++
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"seq\":2}}\n" ++
                "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"seq\":3}}\n",
        );

        var buf: [512]u8 = undefined;
        var reader = peer.reader(io, &buf);

        app.intent = .interrupt;
        try link.perform(&app, &client, arena, .{ .id = "p_1" });
        const req1 = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
        try testing.expect(std.mem.find(u8, req1, "\"method\":\"queue/clear\"") != null);
        try testing.expect(std.mem.find(u8, req1, "\"session\":\"b_side\"") != null);
        try testing.expect(std.mem.find(u8, req1, "\"session\":\"s_main\"") == null);
        const req2 = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
        try testing.expect(std.mem.find(u8, req2, "\"method\":\"turn/interrupt\"") != null);
        try testing.expect(std.mem.find(u8, req2, "\"session\":\"b_side\"") != null);
        try testing.expect(std.mem.find(u8, req2, "\"session\":\"s_main\"") == null);

        app.stop_turn(0, 400);
        try link.perform(&app, &client, arena, .{ .id = "p_1" });
        const req3 = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
        try testing.expect(std.mem.find(u8, req3, "\"method\":\"turn/interrupt\"") != null);
        try testing.expect(std.mem.find(u8, req3, "\"session\":\"s_main\"") != null);
        try testing.expect(std.mem.find(u8, req3, "\"session\":\"b_side\"") == null);
    }

    // Ending /btw's turn clears /btw's stopping_ms and marks /btw idle while main stays running.
    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":2,\"type\":\"turn.completed\"," ++
            "\"data\":{\"turn\":\"t_btw\",\"status\":\"completed\"}}",
    );
    try testing.expect(!app.turn_running());
    try testing.expectEqual(@as(?u64, null), app.btw.stopping_ms_of("b_side"));
    try testing.expectEqual(@as(?u64, null), app.active_stopping_ms());
    try testing.expectEqual(sidebar.RowStatus.idle, sidebar.btw_row_status(&app, 0));
    try testing.expectEqual(client_file.wire.SessionStatus.running, app.session_status(0));
    try testing.expect(app.turn_runs(0));
    try testing.expectEqual(sidebar.RowStatus.running, sidebar.row_status(&app, 0));
}

test "btw: sidebar row tracks own running, unread, failed status and switches cleanly" {
    const sidebar = @import("../../layouts/sidebar/sidebar.zig");
    const Intent = @import("../../app.zig").Intent;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_main", .title = "Main work", .status = .idle }});
    try app.set_current("s_main");
    try app.btw.set("s_main", "b_side");

    // Background /btw turn starts and completes while main is active and idle.
    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":1,\"type\":\"turn.started\"," ++
            "\"data\":{\"id\":\"t_1\",\"status\":\"running\"}}",
    );
    try testing.expectEqual(sidebar.RowStatus.idle, sidebar.row_status(&app, 0));
    try testing.expectEqual(sidebar.RowStatus.running, sidebar.btw_row_status(&app, 0));

    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":2,\"type\":\"turn.completed\"," ++
            "\"data\":{\"turn\":\"t_1\",\"status\":\"completed\"}}",
    );
    try testing.expectEqual(sidebar.RowStatus.idle, sidebar.row_status(&app, 0));
    try testing.expectEqual(sidebar.RowStatus.unread, sidebar.btw_row_status(&app, 0));

    // Clicking /btw row asks to open /btw; clicking parent row while on /btw asks .btw_leave.
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "btw_row");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent{ .btw = .side }, app.intent);

    // Switching to /btw clears unread; a failed agent message in /btw must not fail main.
    app.intent = .none;
    try app.set_current("b_side");
    app.btw.set_unread("b_side", false);
    try testing.expectEqual(sidebar.RowStatus.idle, sidebar.btw_row_status(&app, 0));
    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":3,\"type\":\"item.completed\"," ++
            "\"data\":{\"id\":\"i_err\",\"kind\":\"agent_message\",\"status\":\"failed\"," ++
            "\"data\":{\"text\":\"\",\"error\":\"side failure\"}}}",
    );
    sidebar.sync_active_session_attention(&app);
    try testing.expectEqual(sidebar.RowStatus.failed, sidebar.btw_row_status(&app, 0));
    try testing.expectEqual(sidebar.RowStatus.idle, sidebar.row_status(&app, 0));
    try testing.expect(!app.sessions.items[0].failed);

    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "session_0");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.btw_leave, app.intent);
}

test "btw: closing active /btw preserves main subagents and stopping_ms" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const FakeHost = @import("../../services/link_test.zig").FakeHost;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_main", .title = "Main work", .status = .running }});
    try app.set_current("s_main");
    app.stopping_ms = 500;
    try app.update_subagent(.{ .session = "w_1", .state = "running" });
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.activate_subagent_tab(null);

    try app.btw.set("s_main", "b_side");
    try app.set_current("b_side");
    try testing.expect(app.btw_active());
    try testing.expectEqual(@as(?u64, 500), app.stopping_ms);
    try testing.expectEqual(@as(u32, 1), app.subagent_count());
    try testing.expect(app.subagents.is_pinned(0));

    var fake: FakeHost = try .init(io);
    defer fake.deinit(io);
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "btw-close-keep-root",
        .timeout_ms = 10_000,
    });
    defer client.deinit();
    try client.connect(fake.path());
    var peer = try fake.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"session/subscribe");
    client.served.insert(.@"session/read");
    client.served.insert(.@"session/close");
    var writer = peer.writer(io, &.{});
    // The host is silent: the close still returns, and the side shows until the parent can.
    app.intent = .btw_close;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings("b_side", app.current().?);
    try testing.expect(app.opening != null);
    try testing.expect(app.btw.side_of("s_main") != null);

    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_main\",\"status\":\"running\"," ++
            "\"last_seq\":1},\"items\":[]," ++
            "\"subagents\":[{\"session\":\"w_1\",\"state\":\"running\"}]}}}\n",
    );
    try @import("../../services/link_test.zig").settle_open(&app, &client, arena);
    // The next frame ends the side with no wait for the reply of the host.
    try testing.expect(link.has_pending_work(&app));
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(client.has_async_tag(.side_close, "b_side"));

    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("s_main", app.current().?);
    try testing.expectEqual(@as(?[]const u8, null), app.btw.side_of("s_main"));
    try testing.expectEqual(@as(?u64, 500), app.stopping_ms);
    try testing.expectEqual(@as(u32, 1), app.subagent_count());
    try testing.expect(app.subagents.is_pinned(0));
    try testing.expectEqual(@as(u32, 0), app.side.background.range("b_side").count);
}

test "btw: waiting jump, assoc popover, crumb Enter leave /btw and bg status clears waiting" {
    const sidebar = @import("../../layouts/sidebar/sidebar.zig");
    const Intent = @import("../../app.zig").Intent;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    app.panels.sidebar_w = 340;
    try app.set_sessions(&.{.{
        .id = "s_main",
        .title = "fix{issue=\"#123\"} PR #45",
        .status = .running,
    }});
    try app.set_current("s_main");
    try app.btw.set("s_main", "b_side");
    try app.set_current("b_side");
    try testing.expectEqual(@as(u32, 0), app.subagent_count());
    try testing.expectEqual(@as(?u32, null), app.active_subagent_tab());

    // Blocker 1: jumping to Main's waiting item leaves /btw even with no subagent tab open.
    sidebar.jump_to_waiting_item(&app, .{ .session_index = 0 });
    try testing.expectEqual(Intent.btw_leave, app.intent);
    app.intent = .none;
    sidebar.jump_to_waiting_item(&app, .{});
    try testing.expectEqual(Intent.btw_leave, app.intent);
    app.intent = .none;

    // Blocker 2: keyboard Enter on row 0 (Main) in the crumb dropdown leaves /btw with 0 subagents.
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "crumb_owner");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.crumb_menu.anchor != .none);
    try t.press_key(.enter, .none);
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.btw_leave, app.intent);
    try testing.expect(app.crumb_menu.anchor == .none);
    app.intent = .none;

    // Blocker 3: clicking a parent association popover item while on /btw leaves /btw.
    try t.move_to(ctx, "session_assoc_0");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("assoc_popover") != null);
    try t.click_tag(ctx, "assoc_item_0");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.btw_leave, app.intent);
    app.intent = .none;

    // Polish: background /btw interrupted turn does not mark unread; exit clears stale waiting.
    try app.set_current("s_main");
    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":1,\"type\":\"turn.started\"," ++
            "\"data\":{\"id\":\"t_1\",\"status\":\"running\"}}",
    );
    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":2,\"type\":\"request.opened\"," ++
            "\"data\":{\"id\":\"r_1\"}}",
    );
    try testing.expect(app.btw.waiting_of("s_main"));
    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":3,\"type\":\"turn.completed\"," ++
            "\"data\":{\"turn\":\"t_1\",\"status\":\"interrupted\"}}",
    );
    try testing.expect(!app.btw.unread_of("s_main"));
    try testing.expectEqual(sidebar.RowStatus.waiting, sidebar.btw_row_status(&app, 0));

    _ = try apply_json_event(
        &app,
        arena,
        "{\"session\":\"b_side\",\"seq\":4,\"type\":\"status.updated\"," ++
            "\"data\":{\"busy\":false,\"x-ymir/exit\":{\"code\":1}}}",
    );
    try testing.expect(!app.btw.waiting_of("s_main"));
    try testing.expect(app.btw.failed_of("s_main"));
    try testing.expectEqual(sidebar.RowStatus.failed, sidebar.btw_row_status(&app, 0));
}

test "btw: background side-chat transitions emit notices respecting focus and attention_only" {
    const Btw = @import("Btw.zig");
    var btw: Btw = .{};
    try btw.set("s_main", "b_side");

    // Running -> idle emits .done when focused on main thread (not b_side) and !attention_only.
    try testing.expect(btw.set_status("b_side", .running));
    try testing.expect(btw.set_status("b_side", .idle));
    const done_notice = btw.take_notice("s_main", false);
    try testing.expect(done_notice != null);
    try testing.expectEqual(Btw.NoticeKind.done, done_notice.?.kind);
    try testing.expectEqualStrings("b_side", done_notice.?.side());
    // Consumed once.
    try testing.expectEqual(@as(?Btw.Notice, null), btw.take_notice("s_main", false));

    // Normal completion is suppressed when attention_only is true.
    try testing.expect(btw.set_status("b_side", .running));
    try testing.expect(btw.set_status("b_side", .idle));
    try testing.expectEqual(@as(?Btw.Notice, null), btw.take_notice("s_main", true));

    // Failure notifies even when attention_only is true.
    try testing.expect(btw.set_status("b_side", .running));
    btw.set_failed("b_side", true);
    const fail_notice = btw.take_notice("s_main", true);
    try testing.expect(fail_notice != null);
    try testing.expectEqual(Btw.NoticeKind.failed, fail_notice.?.kind);

    // Waiting for input notifies even when attention_only is true.
    btw.set_waiting("b_side", true);
    const wait_notice = btw.take_notice("other_session", true);
    try testing.expect(wait_notice != null);
    try testing.expectEqual(Btw.NoticeKind.input, wait_notice.?.kind);

    // Focused on the side session itself suppresses background /btw notice.
    try testing.expect(btw.set_status("b_side", .running));
    try testing.expect(btw.set_status("b_side", .idle));
    try testing.expectEqual(@as(?Btw.Notice, null), btw.take_notice("b_side", false));
}
test "btw: clear_notice drops focused side-session notice before switching back to main" {
    const Btw = @import("Btw.zig");
    var btw: Btw = .{};
    try btw.set("s_main", "b_side");

    // Focused side session fails and opens a request: pending_notice is set on the same frame
    // that the foreground session alert fires, so clear_notice(cur) must drop it unconditionally.
    btw.set_attention("b_side", true, true);
    btw.clear_notice("b_side");

    // Switching back to main must not emit a spurious background alert for the viewed event.
    try testing.expectEqual(@as(?Btw.Notice, null), btw.take_notice("s_main", false));
    try testing.expectEqual(@as(?Btw.Notice, null), btw.take_notice("s_main", true));
}
