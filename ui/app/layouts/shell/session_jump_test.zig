//! Each shortcut reopens a stored timeline through the same link as the GUI frame loop.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const client_file = @import("ymir_client");
const App = @import("../../app.zig").App;
const link = @import("../../services/link.zig");
const settle_open_in = @import("../../services/link_test.zig").settle_open_in;
const jumps = @import("session_jump.zig");
const testing = std.testing;
const Testing = titan.testing.Testing;
const Case = enum { previous, next, numbered };

const MAC = builtin.os.tag == .macos;
const CMD: titan.event.Modifiers = .{ .super = MAC, .ctrl = !MAC };
const CMD_SHIFT: titan.event.Modifiers = .{ .super = MAC, .ctrl = !MAC, .shift = true };
const REPLY = "StoredReply";

fn key(char: u21, mods: titan.event.Modifiers) titan.event.Key {
    return .{ .code = .codepoint, .codepoint = char, .mods = mods };
}

fn send(t: *Testing, ctx: *titan.Context, app: *App, event: titan.event.Key) !void {
    try t.push(.{ .key = event });
    _ = try t.settle(ctx, app);
}

fn expect_regions(ctx: *titan.Context) !void {
    for ([_][]const u8{ "title", "sidebar", "prompt_card", "timeline", "prompt", "status" }) |tag| {
        const id = ctx.find_tag(tag) orelse return error.RegionMissing;
        const box = ctx.box_of(id) orelse return error.RegionMissing;
        try testing.expect(box.width > 0 and box.height > 0);
    }
}

fn put_reply(app: *App, client: *client_file.Client, arena: std.mem.Allocator) !void {
    _ = try client.call(arena, .@"turn/start", .{
        .session = app.current().?,
        .input = .{ .text = "Identify this session" },
    });
    const messages_max = 20_000;
    for (0..messages_max) |_| {
        const message = try client.next_message(arena);
        try testing.expect(try link.apply(app, arena, message) != .resync);
        if (message == .event and message.event.type == .@"turn.completed") return;
    }
    return error.TurnDidNotFinish;
}

fn reopen(case: Case) !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: client_file.fixture.Fixture = .{};
    defer host.stop(io);
    try host.start(gpa, io, &.{ "--text", REPLY });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "session-jump-test",
        .timeout_ms = client_file.fixture.TIMEOUT_MS,
    });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(host.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project = hello.host.?.projects[0].id;
    const count: u32 = if (case == .numbered) 9 else 3;
    for (0..count) |_| _ = try client.call(arena, .@"session/create", .{ .project = project });

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, .{ .id = project });
    try testing.expectEqual(count, app.session_count());
    const target: u32 = if (case == .next) 1 else count - 1;
    const target_id = try arena.dupe(u8, app.session_id(target));
    const start_id = try arena.dupe(u8, app.session_id(0));
    try link.open(&app, &client, arena, target_id);
    try put_reply(&app, &client, arena);
    try link.open(&app, &client, arena, start_id);

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1440, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_regions(ctx);
    try testing.expect(std.mem.find(u8, t.recorded(), REPLY) == null);
    const shortcut = switch (case) {
        .previous => key('{', CMD_SHIFT),
        .next => key(']', CMD_SHIFT),
        .numbered => key('9', CMD),
    };
    var held = shortcut;
    held.action = .repeat;
    try send(&t, ctx, &app, held);
    try testing.expectEqual(.none, app.intent);
    const wrong = key(shortcut.codepoint, .{
        .super = !MAC,
        .ctrl = MAC,
        .shift = shortcut.mods.shift,
    });
    try send(&t, ctx, &app, wrong);
    try testing.expectEqual(.none, app.intent);
    switch (case) {
        .previous => {
            app.palette.open_settings();
            _ = try t.settle(ctx, &app);
            try testing.expect(app.modal_shown);
            try send(&t, ctx, &app, shortcut);
            try testing.expectEqual(.none, app.intent);
            try t.press_key(.escape, .{});
            _ = try t.settle(ctx, &app);
            try testing.expect(!app.palette.shown);
            // The cursor is not the open session. Step from the open session.
            app.selected = target;
            // A read-only subagent owns the center, but it does not supply the session order.
            try app.subagents.update(.{ .session = "subagent", .state = "running" });
            app.open_subagent(0);
            // The link takes the subagent read before the next key; this test has no such subagent.
            try testing.expectEqual(.subagent_read, app.take_intent());
            app.focus = .timeline;
            _ = try t.settle(ctx, &app);
            try testing.expect(ctx.find_tag("subagent_bar_back") != null);
        },
        .next => {},
        .numbered => {
            // Hidden rows have no number. Show more makes the ninth row addressable.
            try send(&t, ctx, &app, shortcut);
            try testing.expectEqual(.none, app.intent);
            try t.click_tag(ctx, "show_more");
            _ = try t.settle(ctx, &app);
            for ([_][]const u8{ "side_active_only", "project_0" }) |toggle| {
                try t.click_tag(ctx, toggle);
                _ = try t.settle(ctx, &app);
                try send(&t, ctx, &app, key('2', CMD));
                try testing.expectEqual(.none, app.intent);
                try t.click_tag(ctx, toggle);
                _ = try t.settle(ctx, &app);
            }
        },
    }
    try send(&t, ctx, &app, shortcut);
    try link.perform(&app, &client, arena, .{ .id = project });
    try settle_open_in(&app, &client, arena, .{ .id = project });
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings(target_id, app.current().?);
    var tag_bytes: [32]u8 = undefined;
    const row_tag = try std.mem.print(&tag_bytes, " tag=session_{d}\n", .{target});
    const row_end = std.mem.find(u8, t.recorded(), row_tag) orelse return error.RowMissing;
    const row = t.recorded()[0..row_end];
    const start = std.mem.findScalarLast(u8, row, '\n') orelse 0;
    try testing.expect(std.mem.find(u8, row[start..], " color=selection ") != null);
    try testing.expectEqual(null, app.active_subagent_tab());
    try testing.expect(std.mem.find(u8, t.recorded(), REPLY) != null);
    try expect_regions(ctx);
}

test "session jump: previous wraps to the last host session" {
    try reopen(.previous);
}

test "session jump: next opens the next visible host session" {
    try reopen(.next);
}

test "session jump: numbered row opens its host session" {
    try reopen(.numbered);
}

// reference: src/gui/app_input.odin:275-281 (only Cmd+Shift+[ and Cmd+Shift+], also as the
// brace keys, move between sessions)
test "session jump: exact chords and row order with no open row" {
    var app: App = .init(testing.allocator);
    defer app.deinit();
    const previous = jumps.binding(key('[', CMD_SHIFT)).?;
    const next = jumps.binding(key(']', CMD_SHIFT)).?;
    try testing.expectEqual(null, previous.target(&app));
    try testing.expectEqual(null, next.target(&app));
    try testing.expectEqual(.next, jumps.binding(key('}', CMD_SHIFT)).?);
    try testing.expectEqual(null, jumps.binding(key(']', CMD)));
    try testing.expectEqual(null, jumps.binding(key('1', CMD_SHIFT)));
    try testing.expectEqual(null, jumps.binding(key('0', CMD)));
    var alt = CMD;
    alt.alt = true;
    try testing.expectEqual(null, jumps.binding(key('2', alt)));
    const both: titan.event.Modifiers = .{ .super = true, .ctrl = true };
    try testing.expectEqual(null, jumps.binding(key('2', both)));
    const both_shift: titan.event.Modifiers = .{ .super = true, .ctrl = true, .shift = true };
    try testing.expectEqual(null, jumps.binding(key(']', both_shift)));
    for (0..9) |rank| {
        const digit: u21 = @intCast('1' + rank);
        try testing.expectEqual(rank, jumps.binding(key(digit, CMD)).?.numbered);
    }
    try app.add_session("s_a");
    try app.add_session("s_b");
    // Put the second list entry first in the plan, independently of the host's page order.
    const pins = &app.ui_state.pinned_sessions;
    try @import("../../state/state.zig").add_pin(testing.allocator, pins, app.session_id(1));
    try testing.expectEqual(0, previous.target(&app).?);
    try testing.expectEqual(1, next.target(&app).?);
    try testing.expectEqual(1, jumps.binding(key('1', CMD)).?.target(&app).?);
    try app.set_current(app.session_id(0));
    try testing.expectEqual(1, next.target(&app).?);
}

// reference: src/gui/app_input.odin:240 (Control+Tab, Control+Shift+Tab) and
// src/gui/app_tabs.odin:442 (center_tab_step: Main, then the subagents as shown, wrapping).
test "keys: Control Tab steps the center tabs, Control Shift Tab steps back, both wrap" {
    const gpa = testing.allocator;
    const metrics_cases = [_]titan.Metrics{
        .cells(180, 40),
        .pixels(.{ .width = 1480, .height = 720 }, 1),
    };
    const next_tab: titan.event.Key = .{ .code = .tab, .mods = .{ .ctrl = true } };
    const previous_tab: titan.event.Key = .{
        .code = .tab,
        .mods = .{ .ctrl = true, .shift = true },
    };
    for (metrics_cases) |metrics| {
        var app: App = .init(gpa);
        defer app.deinit();
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        try app.set_current("s_1");
        for ([_][]const u8{ "alpha", "bravo" }, 0..) |label, i| {
            try app.subagents.update(.{ .session = label, .state = "running" });
            app.open_subagent(@intCast(i));
            app.toggle_subagent_tab_pin(@intCast(i));
        }
        app.activate_subagent_tab(null);
        _ = try t.settle(ctx, &app);
        try send(&t, ctx, &app, next_tab);
        try testing.expectEqual(@as(?u32, 0), app.active_subagent_tab());
        try send(&t, ctx, &app, next_tab);
        try testing.expectEqual(@as(?u32, 1), app.active_subagent_tab());
        try send(&t, ctx, &app, next_tab);
        try testing.expectEqual(@as(?u32, null), app.active_subagent_tab());
        try send(&t, ctx, &app, previous_tab);
        try testing.expectEqual(@as(?u32, 1), app.active_subagent_tab());
        try send(&t, ctx, &app, previous_tab);
        try testing.expectEqual(@as(?u32, 0), app.active_subagent_tab());
        try send(&t, ctx, &app, previous_tab);
        try testing.expectEqual(@as(?u32, null), app.active_subagent_tab());
    }
}
