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
        if (message == .event and message.event.type == .@"turn.completed") {
            _ = try link.read_connected(app, client, arena, .{ .id = "" });
            return;
        }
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
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1440, .height = 900 }, 1));
    defer t.deinit();

    try link.load_sessions(&app, &client, arena, project);
    const parent = try arena.dupe(u8, app.session_id(0));
    try link.open(&app, &client, arena, parent);
    // Write session-scoped model, thinking and access mode on the parent.
    var values: std.json.ObjectMap = .{};
    try values.put(arena, "model", .{ .string = "fake/m" });
    try values.put(arena, "thinking", .{ .string = "high" });
    try values.put(arena, "mode", .{ .string = "ask" });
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
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1440, .height = 900 }, 1));
    defer t.deinit();

    try link.load_sessions(&app, &client, arena, project);
    const parent = try arena.dupe(u8, app.session_id(0));
    try link.open(&app, &client, arena, parent);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("main_tab") != null);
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
        if (cmd.z != ymui.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        if (tip_joined.items.len > 0) try tip_joined.append(gpa, ' ');
        try tip_joined.appendSlice(gpa, ctx.event_text(cmd.kind.text.text));
    }
    try testing.expectEqualStrings(@import("Btw.zig").TEXT_TIP, tip_joined.items);

    // Clicking Main tab returns to parent while keeping the /btw tab visible.
    try t.click_tag(ctx, "main_tab");
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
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
    try link.perform(&app, &client, arena, project);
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
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings(parent, app.current().?);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("btw_tab") == null);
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
    try link.perform(&app, &client, arena, project);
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
    try link.perform(&app, &client, arena, project);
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
    const status_file = @import("status.zig");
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
    const ctx = try ymui.Context.create(gpa, .{});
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
    try link.perform(&app, &client, arena, project);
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
    try link.perform(&app, &client, arena, project);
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
    try link.perform(&app, &client, arena, project);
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
    const ctx = try ymui.Context.create(gpa, .{});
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
    try testing.expectEqual(@import("app.zig").Intent{ .btw = .side }, app.intent);
    try testing.expectEqual(.composer, app.focus);
}
