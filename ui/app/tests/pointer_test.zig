//! The app with the pointer, the clipboard and the IME, through the ymui testing renderer: a
//! press gives a pane the keys, a press on a timeline row selects it, a double press or a press
//! on the chevron opens it, the wheel scrolls the pane under the pointer, the sideways wheel
//! and Shift with the wheel move the selected row's code sideways, a press and a drag
//! in the composer place the caret and select, Ctrl+C and Cmd+C copy, a paste stops at the
//! composer's limit, the window title follows the session, and an IME composition shows at
//! the caret until it commits.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../app.zig");
const composer_file = @import("../pages/chat/composer/composer.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const Metrics = titan.Metrics;
const Point = titan.metrics.Point;
const App = app_file.App;
const gpa = testing.allocator;

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .running },
    .{ .id = "s_beta", .status = .idle },
};

/// A user message, an agent message with a code block, a tool call with output and a nested
/// call, and a notice.
const snapshot_json =
    \\{"snapshot_seq":9,"session":{"id":"s_beta","status":"idle","last_seq":9},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Run the tests\nand fix them"}},
    \\  {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"I run them:\n```zig\nzig build test\n```\nDone."}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"bash","args":{"command":"ls"},"output":"two\nlines","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_4","kind":"tool_call","status":"failed","data":{"tool":"bash","args":{"command":"false"},"parent":"i_3","x-ymir/call_id":"c_1/1"}},
    \\  {"id":"i_5","kind":"notice","status":"completed","data":{"level":"info","text":"Context folded"}}
    \\ ]}
;

/// A wide frame: the sidebar shows, and every timeline line is in view.
const wide: Metrics = .cells(120, 30);

const Screen = struct {
    arena_state: std.heap.ArenaAllocator,
    app: App,
    ctx: *Context,
    t: Testing,

    /// The app with `s_beta` open and its timeline loaded, settled in `frame_metrics`.
    fn init(screen: *Screen, frame_metrics: Metrics) !void {
        screen.arena_state = .init(gpa);
        errdefer screen.arena_state.deinit();
        const arena = screen.arena_state.allocator();
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_sessions(&sessions);
        try screen.app.set_current("s_beta");
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const snapshot =
            try std.json.parseFromSliceLeaky(wire.Snapshot, arena, snapshot_json, options);
        try screen.app.timeline.load(arena, snapshot);
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, frame_metrics);
        errdefer screen.t.deinit();
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
        screen.arena_state.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn box(screen: *const Screen, tag: []const u8) !titan.metrics.Rect {
        const id = screen.ctx.find_tag(tag) orelse return error.TagNotFound;
        return screen.ctx.box_of(id) orelse error.TagNotFound;
    }

    /// The index of the first timeline line of `row` with `kind`.
    fn line_of(
        screen: *const Screen,
        row: u32,
        kind: @import("../pages/chat/timeline/timeline_view.zig").LineKind,
    ) !u32 {
        const view = &screen.app.view;
        for (0..view.line_count()) |index| {
            const line = view.line_at(@intCast(index));
            if (line.row == row and line.kind == kind) return @intCast(index);
        }
        return error.LineNotFound;
    }

    /// A point on timeline line `index` (the list shows from line `first`), `x` cells in.
    fn timeline_point(screen: *const Screen, index: u32, first: u32, x: f32) !Point {
        const list = try screen.box("timeline");
        const line = screen.ctx.metrics.line;
        const y = list.y + @as(f32, @floatFromInt(index - first)) * line + line / 2;
        return .{ .x = list.x + x, .y = y };
    }

    fn press(screen: *Screen, position: Point, clicks: u8) !void {
        try screen.t.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = position,
            .clicks = clicks,
        } });
        try screen.t.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = position,
            .clicks = clicks,
        } });
    }

    fn command_key(screen: *Screen, codepoint: u21, mods: titan.event.Modifiers) !void {
        try screen.t.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = codepoint,
            .mods = mods,
        } });
    }
};

const copy_sessions = [_]wire.SessionSummary{
    sessions[0], .{ .id = "s_other", .title = "Second session", .status = .idle },
};

fn open_copy_menu(screen: *Screen) !void {
    try screen.app.set_sessions(&copy_sessions);
    try screen.app.set_current(copy_sessions[0].id);
    try screen.settle();
    const position = try Testing.center_of(screen.ctx, "session_1");
    try screen.t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = position } });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("session_copy_id") != null);
    try testing.expectEqualStrings(copy_sessions[0].id, screen.app.current().?);
    try testing.expectEqual(0, screen.app.selected);
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
}

test "sidebar Copy ID: copy the second session without opening it" {
    var screen: Screen = undefined;
    try screen.init(.pixels(.{ .width = 1000, .height = 600 }, 1));
    defer screen.deinit();
    try open_copy_menu(&screen);
    const region_tags = .{ "sessions", "timeline", "prompt_card", "center_tabs" };
    var regions: [region_tags.len]titan.metrics.Rect = undefined;
    inline for (region_tags, &regions) |tag, *region| {
        region.* = try screen.box(tag);
        try testing.expect(region.width > 0 and region.height > 0);
    }
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Copy ID\"") != null);
    try screen.t.click_tag(screen.ctx, "session_copy_id");
    try screen.settle();
    try testing.expectEqualStrings("s_other", screen.t.clipboard_text());
    try testing.expectEqualStrings(copy_sessions[0].id, screen.app.current().?);
    try testing.expectEqual(0, screen.app.selected);
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    try testing.expect(screen.ctx.find_tag("ctx_menu") == null);
    inline for (region_tags, regions) |tag, region| {
        try testing.expectEqual(region, try screen.box(tag));
    }
}

test "sidebar Copy ID: the menu follows the session when a new listing moves it" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    try open_copy_menu(&screen);
    try screen.app.set_sessions(&.{ copy_sessions[1], copy_sessions[0] });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "session_copy_id");
    try screen.settle();
    try testing.expectEqualStrings("s_other", screen.t.clipboard_text());
    try testing.expectEqualStrings(copy_sessions[0].id, screen.app.current().?);
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
}

test "sidebar Copy ID: a replacement at the old index cannot take a pending menu click" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    try open_copy_menu(&screen);
    try screen.t.clipboard_set("keep");
    try screen.t.click_tag(screen.ctx, "session_copy_id");
    try screen.app.set_sessions(&.{ copy_sessions[0], sessions[1] });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ctx_menu") == null);
    try testing.expectEqualStrings("keep", screen.t.clipboard_text());
    try testing.expectEqualStrings(copy_sessions[0].id, screen.app.current().?);
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
}

test "sidebar Copy ID: Escape and an outside press dismiss without copying" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    try screen.t.clipboard_set("keep");
    for ([_]bool{ false, true }) |outside| {
        try open_copy_menu(&screen);
        if (outside) {
            try screen.t.click_tag(screen.ctx, "prompt");
        } else {
            try screen.t.press_key(.escape, .{});
        }
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("ctx_menu") == null);
        try testing.expectEqualStrings("keep", screen.t.clipboard_text());
        try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
        if (outside) try testing.expectEqual(.composer, screen.app.focus);
    }
}

test "app pointer: a press gives the keys to the pane under it" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    try testing.expectEqual(.sidebar, screen.app.focus);
    try screen.t.click(try Testing.center_of(screen.ctx, "timeline"));
    try screen.settle();
    try testing.expectEqual(.timeline, screen.app.focus);
    try screen.t.click(try Testing.center_of(screen.ctx, "prompt"));
    try screen.settle();
    try testing.expectEqual(.composer, screen.app.focus);
    // Empty space in the sidebar pane: not the search button or a session row.
    const sidebar = try screen.box("sidebar");
    try screen.t.click(.{ .x = sidebar.x + 1.5, .y = sidebar.y + sidebar.height - 0.5 });
    try screen.settle();
    try testing.expectEqual(.sidebar, screen.app.focus);
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    try screen.t.click_tag(screen.ctx, "session_0");
    try screen.settle();
    try testing.expectEqual(app_file.Intent{ .open = 0 }, screen.app.take_intent());
    try testing.expectEqual(.composer, screen.app.focus);
}

test "app pointer: a press selects a timeline row; a double press or the chevron opens it" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    const message = try screen.line_of(1, .text);
    try screen.press(try screen.timeline_point(message, 0, 4), 1);
    try screen.settle();
    try testing.expectEqual(.timeline, screen.app.focus);
    try testing.expectEqual(@as(?u32, 1), screen.app.view.cursor);
    // A double press on a message opens nothing.
    try screen.press(try screen.timeline_point(message, 0, 4), 2);
    try screen.settle();
    try testing.expect(!screen.app.view.open.isSet(1));

    // A double press on the call's text opens it, and one more closes it. The call has a failed
    // call, so it stays out of a group (reference: src/gui/app_compact_live.odin:47-49).
    try testing.expect(screen.line_of(2, .work) == error.LineNotFound);
    const call = try screen.line_of(2, .tool);
    try screen.press(try screen.timeline_point(call, 0, 6), 1);
    try screen.press(try screen.timeline_point(call, 0, 6), 2);
    try screen.settle();
    try testing.expectEqual(@as(?u32, 2), screen.app.view.cursor);
    try testing.expect(screen.app.view.open.isSet(2));
    try testing.expect(try screen.line_of(2, .output) > call);
    try screen.press(try screen.timeline_point(call, 0, 6), 1);
    try screen.press(try screen.timeline_point(call, 0, 6), 2);
    try screen.settle();
    try testing.expect(!screen.app.view.open.isSet(2));

    // A press on the chevron opens it; the double press's second press does nothing more.
    try screen.press(try screen.timeline_point(call, 0, 0.5), 1);
    try screen.press(try screen.timeline_point(call, 0, 0.5), 2);
    try screen.settle();
    try testing.expect(screen.app.view.open.isSet(2));
    try screen.press(try screen.timeline_point(call, 0, 0.5), 1);
    try screen.settle();
    try testing.expect(!screen.app.view.open.isSet(2));
    // The nested call's chevron is after its indent (2 cells) and the gap (1 cell).
    const nested = try screen.line_of(3, .tool);
    try screen.press(try screen.timeline_point(nested, 0, 3.5), 1);
    try screen.settle();
    try testing.expectEqual(@as(?u32, 3), screen.app.view.cursor);
    try testing.expect(screen.app.view.open.isSet(3));
}

// reference: src/gui/app_compact_live_test.odin:201-207 (a wheel event goes to the scroll region
// under the mouse, through the UI's scroll-region ownership)
test "app pointer: the wheel scrolls the timeline under it, not over the sidebar" {
    var screen: Screen = undefined;
    try screen.init(.cells(120, 10));
    defer screen.deinit();
    const list = try screen.box("timeline");
    const rows: u32 = @intFromFloat(list.height / screen.ctx.metrics.line);
    const count = screen.app.view.line_count();
    try testing.expect(count > rows + 2);
    // The view follows the end: its first line is `count - rows`.
    const end_first = count - rows;
    try screen.t.push(.{ .wheel = .{
        .position = try Testing.center_of(screen.ctx, "sidebar"),
        .delta = .{ .x = 0, .y = -2 },
    } });
    try screen.settle();
    try screen.press(try screen.timeline_point(end_first, end_first, 4), 1);
    try screen.settle();
    try testing.expectEqual(screen.app.view.line_at(end_first).row, screen.app.view.cursor.?);

    // Up by 2 over the timeline: its top line is 2 lines earlier, also in the next frames.
    screen.app.view.key(&screen.app.timeline, .follow);
    try screen.settle();
    try screen.t.push(.{ .wheel = .{
        .position = try Testing.center_of(screen.ctx, "timeline"),
        .delta = .{ .x = 0, .y = -2 },
    } });
    try screen.settle();
    try screen.settle();
    // The press can open the call it hits: the end is taken again.
    const first = screen.app.view.line_count() - rows - 2;
    var top = first;
    // A blank line has no row to select: the line under it.
    if (screen.app.view.line_at(top).kind == .blank) top += 1;
    try screen.press(try screen.timeline_point(top, first, 4), 1);
    try screen.settle();
    try testing.expectEqual(screen.app.view.line_at(top).row, screen.app.view.cursor.?);
}

fn label_box(frame: *const titan.Frame, label: []const u8) !titan.metrics.Rect {
    for (frame.commands) |item| {
        if (item.kind == .text and std.mem.eql(u8, label, frame.bytes(item.kind.text.text)))
            return item.box;
    }
    return error.LabelNotFound;
}

test "app pointer: the pixel timeline hint follows the measured wheel displacement" {
    const fine = try check_pixel_wheel(2);
    // The same wheel step lands between two density-1 device pixels.
    try testing.expect(fine != @round(fine));
    try testing.expectEqual(@round(fine), try check_pixel_wheel(1));
}

fn check_pixel_wheel(density: f32) !f32 {
    var screen: Screen = undefined;
    var metrics: Metrics = .pixels(.{ .width = 1200, .height = 380 }, 1);
    metrics.density = density;
    try screen.init(metrics);
    defer screen.deinit();
    screen.app.view.cursor = 0;
    try screen.settle();
    const list = try screen.box("timeline");
    const before = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const before_hint = before.scroll_hints.first() orelse return error.MissingScrollHint;
    try testing.expectEqual(list, before_hint.box);
    const bubble = try screen.box("user_bubble");
    const origin = before_hint.offset_y;
    const previous = try label_box(&before, "I run them:");
    // Scroll to end floats over the bottom center of the list. Wheel on exposed content.
    try screen.t.push(.{ .wheel = .{
        .position = .{ .x = list.x + 2, .y = list.y + 2 },
        .delta = .{ .x = 0, .y = 2.525 },
    } });
    const after = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const after_hint = after.scroll_hints.first() orelse return error.MissingScrollHint;
    const current = try label_box(&after, "I run them:");
    try testing.expect(current.y < previous.y);
    try testing.expectEqual(previous.x, current.x);
    try testing.expectEqual(previous.width, current.width);
    try testing.expectEqual(previous.height, current.height);
    const movement = previous.y - current.y;
    try testing.expectEqual(movement, after_hint.offset_y - origin);
    try testing.expectEqual(bubble.width, (try screen.box("user_bubble")).width);
    const pixels = after_hint.offset_y * density;
    try testing.expectEqual(@round(pixels), pixels);
    try testing.expectEqual(list, after_hint.box);
    const edges = [_]f32{ list.x, list.y, list.x + list.width, list.y + list.height };
    if (density == 2) for (edges) |edge| {
        const physical = edge * metrics.density;
        try testing.expectEqual(@trunc(physical), physical);
    };
    for (after.commands) |item| {
        if (item.kind == .scissor_start and std.meta.eql(list, item.box)) break;
    } else return error.MissingTimelineScissor;

    try screen.t.push(.{ .motion = .{ .position = .{ .x = 0, .y = 0 } } });
    const away = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const clipped = try screen.box("user_bubble");
    try testing.expect(clipped.height < bubble.height);
    try testing.expectEqual(bubble.width, clipped.width);
    const copy_in_list = struct {
        fn find(frame: *const titan.Frame, area: titan.metrics.Rect) !titan.metrics.Rect {
            const glyph = titan.command.Icon.copy.glyph();
            for (frame.commands) |item| {
                if (item.kind != .text) continue;
                if (!area.contains(item.box.center())) continue;
                if (std.mem.eql(u8, glyph, frame.bytes(item.kind.text.text))) return item.box;
            }
            return error.LabelNotFound;
        }
    }.find;
    try testing.expectError(error.LabelNotFound, copy_in_list(&away, list));
    // The top of the bubble is above the list: point at the part in view.
    const bottom = clipped.y + clipped.height;
    try testing.expect(clipped.y < list.y and bottom > list.y);
    const visible: Point = .{ .x = clipped.center().x, .y = (list.y + bottom) / 2 };
    try screen.t.push(.{ .motion = .{ .position = visible } });
    const hover = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    _ = try copy_in_list(&hover, list);
    try testing.expectEqual(clipped, try screen.box("user_bubble"));
    return movement;
}

/// A press, a frame, a release and a frame on the element with `tag`, at its center.
fn click_held(screen: *Screen, tag: []const u8) !void {
    const point = try Testing.center_of(screen.ctx, tag);
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    if (screen.ctx.find_tag(tag) == null) return error.ButtonGoneWhileHeld;
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
}

test "app pointer: one click on a hover-only Copy icon copies once" {
    var screen: Screen = undefined;
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const text = try label_box(&frame, "I run them:");
    try screen.t.push(.{ .motion = .{ .position = text.center() } });
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try click_held(&screen, "copy_message");
    try testing.expectEqualStrings(
        "I run them:\n```zig\nzig build test\n```\nDone.",
        screen.t.clipboard_text(),
    );
    try screen.t.push(.{ .motion = .{ .position = (try screen.box("markdown_fence")).center() } });
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try click_held(&screen, "copy_fence");
    try testing.expectEqualStrings("zig build test", screen.t.clipboard_text());
}

test "app pointer: a Copy that the clipboard refuses shows a notice" {
    var screen: Screen = undefined;
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    const toasts_file = @import("../layouts/shell/toasts.zig");
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const text = try label_box(&frame, "I run them:");
    try screen.t.push(.{ .motion = .{ .position = text.center() } });
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    screen.t.clipboard_refuse = true;
    try click_held(&screen, "copy_message");
    try testing.expectEqualStrings("", screen.t.clipboard_text());
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try testing.expectEqual(1, screen.app.toasts.count);
    try testing.expectEqualStrings(toasts_file.COPY_REFUSED, screen.app.toasts.list[0].text());
    // The notice is the toast card at the bottom right, as the other toasts.
    const notice = try screen.box("toast");
    try testing.expectEqual(1200 - 24, notice.x + notice.width);
    try testing.expect(notice.y + notice.height <= 700 - 24);
    // The next copy that goes shows no second notice.
    screen.t.clipboard_refuse = false;
    try click_held(&screen, "copy_message");
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try testing.expectEqual(1, screen.app.toasts.count);
    try testing.expectEqualStrings(
        "I run them:\n```zig\nzig build test\n```\nDone.",
        screen.t.clipboard_text(),
    );
}

test "app pointer: the sideways wheel and Shift with the wheel move the selected row's code" {
    var screen: Screen = undefined;
    // A narrow frame: the code line "zig build test" is wider than the timeline.
    try screen.init(.cells(10, 30));
    defer screen.deinit();
    const view = &screen.app.view;
    const code = try screen.line_of(1, .code);
    try screen.press(try screen.timeline_point(code, 0, 4), 1);
    try screen.settle();
    try testing.expectEqual(@as(?u32, 1), view.cursor);
    const center = try Testing.center_of(screen.ctx, "timeline");
    // A horizontal wheel (a trackpad swipe) of one unit: one Left or Right step.
    try screen.t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 1, .y = 0 } } });
    try screen.settle();
    const step = @import("../pages/chat/timeline/timeline_view.zig").SHIFT_STEP_COLUMNS;
    const after_swipe = view.shift;
    try testing.expect(after_swipe > 0);
    try testing.expect(after_swipe <= step);
    // The list does not scroll with a sideways wheel.
    try testing.expectEqual(@as(?u32, 1), view.cursor);
    // Shift with the vertical wheel goes back to the left; fractions add up.
    for (0..4) |_| {
        try screen.t.push(.{ .wheel = .{
            .position = center,
            .delta = .{ .x = 0, .y = -0.25 },
            .mods = .{ .shift = true },
        } });
    }
    try screen.settle();
    try testing.expectEqual(0, view.shift);
    try screen.t.push(.{ .wheel = .{
        .position = center,
        .delta = .{ .x = 0, .y = 1 },
        .mods = .{ .shift = true },
    } });
    try screen.settle();
    try testing.expectEqual(after_swipe, view.shift);
}

test "app pointer: a press places the composer's caret; a drag selects and Cmd+C copies" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    screen.app.composer.set_text("hello world");
    try screen.settle();
    const prompt = try screen.box("prompt");
    const y = prompt.y + 0.5;
    const x = prompt.x;
    try screen.t.click(.{ .x = x + 5.2, .y = y });
    try screen.settle();
    try testing.expectEqual(.composer, screen.app.focus);
    try screen.t.type_char('X');
    try screen.settle();
    try testing.expectEqualStrings("helloX world", screen.app.composer.text());

    // A drag from the start over "hello" selects it; Cmd+C copies it and changes nothing.
    const from: Point = .{ .x = x, .y = y };
    const to: Point = .{ .x = x + 5.2, .y = y };
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try screen.t.push(.{ .motion = .{ .position = to, .button = .left } });
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    try screen.settle();
    try screen.command_key('c', .{ .super = true });
    try screen.settle();
    try testing.expectEqualStrings("hello", screen.t.clipboard_text());
    try testing.expectEqualStrings("helloX world", screen.app.composer.text());
    // Ctrl+X cuts the same way.
    try screen.command_key('x', .{ .ctrl = true });
    try screen.settle();
    try testing.expectEqualStrings("X world", screen.app.composer.text());
    // Cmd with Ctrl is not a shortcut.
    try screen.command_key('a', .{ .ctrl = true, .super = true });
    try screen.t.type_char('!');
    try screen.settle();
    try testing.expectEqualStrings("!X world", screen.app.composer.text());
}

test "app pointer: Ctrl+C and Cmd+C copy the timeline's row" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    screen.app.focus = .timeline;
    try screen.t.press_key(.up, .{});
    try screen.command_key('c', .{ .ctrl = true });
    try screen.settle();
    try testing.expectEqualStrings("Context folded", screen.t.clipboard_text());
    try screen.t.press_key(.up, .{});
    try screen.t.press_key(.up, .{});
    try screen.command_key('c', .{ .super = true });
    try screen.settle();
    try testing.expectEqualStrings("two\nlines", screen.t.clipboard_text());
    // Ctrl+Shift+C is not a copy.
    try screen.t.press_key(.up, .{});
    try screen.command_key('c', .{ .ctrl = true, .shift = true });
    try screen.settle();
    try testing.expectEqualStrings("two\nlines", screen.t.clipboard_text());
}

test "app pointer: a paste stops at the composer's limit" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    screen.app.focus = .composer;
    // A big paste is a chip: the text before the paste fills the box but 100 bytes.
    const filled = try gpa.alloc(u8, composer_file.TEXT_BYTES_MAX - 100);
    defer gpa.free(filled);
    @memset(filled, 'y');
    screen.app.composer.set_text(filled);
    try screen.settle();
    var pasted: [200]u8 = undefined;
    @memset(&pasted, 'x');
    // A two-byte codepoint across the limit does not go in by half.
    pasted[99] = 0xc3;
    pasted[100] = 0xa9;
    try screen.t.paste(&pasted);
    try screen.settle();
    try testing.expectEqual(composer_file.TEXT_BYTES_MAX - 1, screen.app.composer.len);
}

test "app pointer: an IME composition shows at the caret and goes in only when it commits" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    screen.app.focus = .composer;
    screen.app.composer.set_text("ab");
    try screen.settle();
    const events = &screen.t.script.events;
    const span = try events.append_text(gpa, "にほ");
    try screen.t.push(.{ .compose = .{ .text = span, .cursor = 3 } });
    try screen.settle();
    try testing.expectEqualStrings("ab", screen.app.composer.text());
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "にほ") != null);
    try testing.expectEqualStrings("にほ", screen.ctx.composition()[0]);

    // Enter and Backspace while it composes are the IME's: nothing is sent or deleted.
    try screen.t.press_key(.enter, .{});
    try screen.t.press_key(.backspace, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    try testing.expectEqualStrings("ab", screen.app.composer.text());

    // The commit: the composition ends and its text goes in at the caret.
    const empty = try events.append_text(gpa, "");
    try screen.t.push(.{ .compose = .{ .text = empty } });
    try screen.t.write_text("日本");
    try screen.settle();
    try testing.expectEqualStrings("ab日本", screen.app.composer.text());
    try testing.expectEqualStrings("", screen.ctx.composition()[0]);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "にほ") == null);

    // A press on another pane drops a composition.
    try screen.t.push(.{ .compose = .{ .text = try events.append_text(gpa, "x") } });
    try screen.settle();
    try screen.t.click(try Testing.center_of(screen.ctx, "timeline"));
    try screen.settle();
    try testing.expectEqualStrings("", screen.ctx.composition()[0]);
    try testing.expectEqualStrings("ab日本", screen.app.composer.text());
}

test "app pointer: a press on an open popup stays in the popup, not in the pane under it" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    try testing.expectEqual(.modal, screen.app.popup_style);
    // The sidebar gear opens the settings window: the palette navigation is the popup here.
    screen.app.palette.open_settings();
    try screen.settle();
    try testing.expect(screen.app.palette.shown);
    const focus = screen.app.focus;
    const cursor = screen.app.view.cursor;
    // A point of the palette's layer over the timeline pane.
    const palette = try screen.box("palette");
    const timeline = try screen.box("timeline");
    // The palette starts over the title strip: a point of it under the strip.
    const position: Point = .{
        .x = palette.x + palette.width / 2,
        .y = @max(palette.y, timeline.y) + 0.5,
    };
    try testing.expect(palette.contains(position));
    try testing.expect(timeline.contains(position));
    try screen.press(position, 1);
    try screen.settle();
    try testing.expectEqual(focus, screen.app.focus);
    try testing.expectEqual(cursor, screen.app.view.cursor);
}

test "app pointer: a press after the key that opens a popup, in one frame, stays in the popup" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    // Measure where the settings popup overlaps the timeline before reopening it.
    screen.app.palette.open_settings();
    try screen.settle();
    const palette = try screen.box("palette");
    const timeline = try screen.box("timeline");
    const position: Point = .{
        .x = palette.x + palette.width / 2,
        .y = @max(palette.y, timeline.y) + 0.5,
    };
    try testing.expect(palette.contains(position));
    try testing.expect(timeline.contains(position));
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.app.palette.shown);
    try testing.expect(!screen.app.modal_shown);
    const cursor = screen.app.view.cursor;

    // Manage skills opens settings with a key, before the press in the same frame.
    screen.app.palette.skill_rows = false;
    try screen.app.palette.fill(gpa, .{ .skills = &.{.{ .name = "review" }} }, .{}, &.{});
    try screen.settle();
    // In cells the status row keeps the Skills button; the window has it in the More bar.
    try screen.t.click_tag(screen.ctx, "status_skills");
    try screen.settle();
    try testing.expect(screen.app.skills.shown);
    try screen.t.press_key(.end, .{});
    try screen.t.press_key(.enter, .{});
    try screen.press(position, 1);
    try screen.settle();
    try testing.expect(screen.app.palette.shown);
    try testing.expectEqual(.composer, screen.app.focus);
    try testing.expectEqual(cursor, screen.app.view.cursor);
}

test "app pointer: a press before a key in one frame gives the pane the key" {
    var screen: Screen = undefined;
    try screen.init(wide);
    defer screen.deinit();
    screen.app.focus = .timeline;
    try screen.settle();
    // The press gives the composer the keys; its `/` goes in and opens the menu.
    try screen.t.click(try Testing.center_of(screen.ctx, "prompt"));
    try screen.t.type_char('/');
    try screen.settle();
    try testing.expectEqual(.composer, screen.app.focus);
    try testing.expectEqualStrings("/", screen.app.composer.text());
    try testing.expect(screen.app.menu.active);
}

test "app pointer: small wheel steps move the chat by their pixels, down and back to the end" {
    var screen: Screen = undefined;
    var metrics: Metrics = .pixels(.{ .width = 1200, .height = 380 }, 1);
    metrics.density = 2;
    try screen.init(metrics);
    defer screen.deinit();
    screen.app.view.cursor = 0;
    try screen.settle();
    const list = try screen.box("timeline");
    const at: titan.event.Point = .{ .x = list.x + 2, .y = list.y + 2 };
    var frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const start = (frame.scroll_hints.first() orelse return error.MissingScrollHint).offset_y;
    const step = 0.125 * metrics.line;
    // Every step moves the content by the same distance, whatever the rows are.
    var moved: f32 = 0;
    for ([_]f32{ 1, 1, 1, 1, 1, 1, -1, -1, 1, 1, -1 }) |direction| {
        try screen.t.push(.{ .wheel = .{
            .position = at,
            .delta = .{ .x = 0, .y = 0.125 * direction },
        } });
        frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        moved += step * direction;
        const now = (frame.scroll_hints.first() orelse return error.MissingScrollHint).offset_y;
        try testing.expectApproxEqAbs(moved, now - start, 0.5);
    }
}
