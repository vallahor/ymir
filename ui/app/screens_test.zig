//! The app screens through the ymui testing renderer, in both metric sets: the sidebar at a
//! wide and a narrow width and Ctrl+B on each, the sidebar keys, and the timeline of a fixed
//! snapshot with markdown, nested tool calls and an open call.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
const Metrics = ymui.Metrics;
const App = app_file.App;
const gpa = testing.allocator;

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .running },
    .{ .id = "s_beta", .status = .idle },
    .{ .id = "s_gamma", .title = "Write the docs", .status = .interrupted },
};

const cells_wide: Metrics = .cells(120, 10);
const cells_narrow: Metrics = .cells(80, 10);
const pixels_wide: Metrics = .pixels(.{ .width = 1000, .height = 200 }, 1);
const pixels_narrow: Metrics = .pixels(.{ .width = 700, .height = 200 }, 1);

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("testdata/" ++ name), actual);
}

/// The app with the fixed session list; `s_beta` is open.
fn fixed_app(app: *App) !void {
    app.* = .init(gpa);
    errdefer app.deinit();
    try app.set_sessions(&sessions);
    try app.set_current("s_beta");
}

const ctrl_b: ymui.event.Data = .{ .key = .{ .code = .codepoint, .codepoint = 'b', .mods = .{ .ctrl = true } } };

/// The record of the sidebar frame at `frame_metrics`, after Ctrl+B when `toggle`.
fn sidebar_frame(comptime name: []const u8, frame_metrics: Metrics, toggle: bool) !void {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const shown = app.sidebar_visible(&frame_metrics);
    if (toggle) {
        try t.push(ctrl_b);
        _ = try t.settle(ctx, &app);
        try testing.expectEqual(!shown, app.sidebar_visible(&frame_metrics));
    }
    try testing.expectEqual(shown != toggle, ctx.find_tag("sidebar") != null);
    try expect_golden(name, t.recorded());
}

test "app sidebar: a wide frame shows it, in cells" {
    try sidebar_frame("sidebar_wide_cells.txt", cells_wide, false);
}

test "app sidebar: a narrow frame hides it, in cells" {
    try sidebar_frame("sidebar_narrow_cells.txt", cells_narrow, false);
}

test "app sidebar: Ctrl+B hides it in a wide frame, in cells" {
    try sidebar_frame("sidebar_wide_toggle_cells.txt", cells_wide, true);
}

test "app sidebar: Ctrl+B shows it in a narrow frame, in cells" {
    try sidebar_frame("sidebar_narrow_toggle_cells.txt", cells_narrow, true);
}

test "app sidebar: a wide frame shows it, in pixels" {
    try sidebar_frame("sidebar_wide_pixels.txt", pixels_wide, false);
}

test "app sidebar: a narrow frame hides it, in pixels" {
    try sidebar_frame("sidebar_narrow_pixels.txt", pixels_narrow, false);
}

test "app sidebar: Ctrl+B hides it in a wide frame, in pixels" {
    try sidebar_frame("sidebar_wide_toggle_pixels.txt", pixels_wide, true);
}

test "app sidebar: Ctrl+B shows it in a narrow frame, in pixels" {
    try sidebar_frame("sidebar_narrow_toggle_pixels.txt", pixels_narrow, true);
}

test "app sidebar: Up and Down select in range, Enter opens, n makes a session" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, cells_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // The open session is selected.
    try testing.expectEqual(1, app.selected);
    try testing.expect(app.is_current(1));
    try t.press_key(.up, .{});
    try t.press_key(.up, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.selected);
    for (0..4) |_| try t.press_key(.down, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(2, app.selected);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());

    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.create, app.take_intent());

    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .open = 2 }, app.take_intent());
    try testing.expectEqual(app_file.Pane.composer, app.focus);

    // In the composer `n` is text, not a command; Tab gives the keys back to the sidebar.
    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try testing.expectEqualStrings("n", app.composer.text());
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Pane.sidebar, app.focus);
}

test "app sidebar: a click on a row opens its session" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "session_0");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .open = 0 }, app.take_intent());
    try testing.expectEqual(0, app.selected);
}

test "app sidebar: the list refuses more sessions than its limit and a long id" {
    var app: App = .init(gpa);
    defer app.deinit();
    const many = try gpa.alloc(wire.SessionSummary, app_file.SESSIONS_MAX + 1);
    defer gpa.free(many);
    @memset(many, .{ .id = "s_1", .status = .idle });
    try testing.expectError(error.TooManySessions, app.set_sessions(many));
    const long_id = "s_" ++ @as([app_file.SESSION_ID_BYTES_MAX]u8, @splat('x'));
    try testing.expectError(error.SessionIdTooLong, app.set_sessions(&.{.{ .id = long_id, .status = .idle }}));
    try testing.expectError(error.SessionIdTooLong, app.set_current(long_id));
}

/// A session with a user message, an agent message with a code block, a tool call with a
/// nested call, and a notice.
const snapshot_json =
    \\{"snapshot_seq":9,"session":{"id":"s_beta","status":"idle","last_seq":9},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Run the tests\nand fix them"}},
    \\  {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"I run them:\n```zig\nzig build test\n```\nDone."}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"script","args":{"code":"x"},"output":"two\nlines","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_4","kind":"tool_call","status":"failed","data":{"tool":"bash","args":{"command":"false"},"parent":"i_3","x-ymir/call_id":"c_1/1"}},
    \\  {"id":"i_5","kind":"notice","status":"completed","data":{"level":"info","text":"Context folded"}}
    \\ ]}
;

test "app timeline: messages, a code block, nested tool rows, and Enter opens a call" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, snapshot_json, .{ .ignore_unknown_fields = true });
    try app.timeline.load(arena, snapshot);
    app.focus = .timeline;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden("timeline_cells.txt", t.recorded());

    // Up from the end reaches the notice, then the nested call, then its parent.
    for (0..3) |_| try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?u32, 2), app.view.cursor);
    try testing.expect(app.view.open.isSet(2));
    try expect_golden("timeline_open_cells.txt", t.recorded());

    // Enter on a message opens nothing; End follows the end again.
    try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    try t.press_key(.end, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.view.open.isSet(1));
    try testing.expectEqual(@as(?u32, null), app.view.cursor);
}
