const std = @import("std");
const titan = @import("titan");
const App = @import("../../app.zig").App;
const testing = std.testing;
const gpa = testing.allocator;

const Screen = struct {
    app: App,
    ctx: *titan.Context,
    t: titan.testing.Testing,

    fn init(screen: *Screen) !void {
        try screen.init_scaled(1);
    }

    fn init_scaled(screen: *Screen, scale: f32) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_current("s_field");
        screen.app.focus = .composer;
        screen.ctx = try titan.Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, scale));
        errdefer screen.t.deinit();
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn right_click(screen: *Screen, tag: []const u8) !void {
        const point = try titan.testing.Testing.center_of(screen.ctx, tag);
        for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
            try screen.t.push(.{ .mouse = .{
                .button = .right,
                .action = action,
                .position = point,
            } });
        }
        try screen.settle();
    }

    fn open(screen: *Screen) !void {
        try screen.right_click("prompt");
        try testing.expect(screen.ctx.find_tag("field_menu") != null);
    }

    fn undo(screen: *Screen) !void {
        try screen.t.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'z',
            .mods = .{ .super = true },
        } });
        try screen.settle();
    }

    fn pick(screen: *Screen, tag: []const u8) !void {
        try screen.t.click_tag(screen.ctx, tag);
        try screen.settle();
    }
};

// no reference test: the user asked for a menu at the pointer (2026-12-04, lesson 203)
test "field menu: the menu opens at the press point and stays inside the window" {
    for ([_]f32{ 1, 2 }) |scale| {
        var screen: Screen = undefined;
        try screen.init_scaled(scale);
        defer screen.deinit();
        const prompt = screen.ctx.box_of(screen.ctx.find_tag("prompt").?).?;
        const point: titan.metrics.Point = .{
            .x = @floor(prompt.x + prompt.width / 3),
            .y = @floor(prompt.y + prompt.height / 2),
        };
        for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
            try screen.t.push(.{ .mouse = .{
                .button = .right,
                .action = action,
                .position = point,
            } });
        }
        try screen.settle();
        const card = screen.ctx.box_of(screen.ctx.find_tag("field_menu").?).?;
        const window = screen.ctx.metrics.size;
        // The prompt is at the bottom: the card opens up from the pointer, its left edge on it.
        try testing.expectEqual(point.x, card.x);
        try testing.expectEqual(point.y, card.y + card.height);
        try testing.expect(card.y >= 0);
        try testing.expect(card.x + card.width <= window.width);
    }
}

test "field menu: Copy puts the selected UTF-8 bytes on the renderer clipboard" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.write_text("Lé界R");
    try screen.t.press_key(.left, .{});
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.settle();
    try screen.open();
    try screen.pick("field_copy");
    try testing.expectEqualSlices(u8, "é界", screen.t.clipboard_text());
    try testing.expectEqualStrings("Lé界R", screen.app.composer.text());
    try testing.expect(screen.ctx.find_tag("field_menu") == null);
    try testing.expectEqual(screen.ctx.find_tag("prompt").?, screen.ctx.focus);
}

test "field menu: Cut removes only the selection and Undo restores it" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.write_text("left🌱");
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.settle();
    try screen.open();
    try screen.pick("field_cut");
    try testing.expectEqualStrings("🌱", screen.t.clipboard_text());
    try testing.expectEqualStrings("left", screen.app.composer.text());
    try screen.undo();
    try testing.expectEqualStrings("left🌱", screen.app.composer.text());
}

test "field menu: Select All selects the whole field without an edit" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.write_text("all text");
    try screen.settle();
    const edits = screen.app.composer.undo.undo_count();
    try screen.open();
    try screen.pick("field_select_all");
    try screen.open();
    try screen.pick("field_copy");
    try testing.expectEqualStrings("all text", screen.t.clipboard_text());
    try testing.expectEqual(edits, screen.app.composer.undo.undo_count());
}

test "field menu: Paste uses current clipboard bytes and replaces the selection" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.write_text("start ø");
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.settle();
    try screen.t.clipboard_set("old");
    try screen.open();
    try screen.t.clipboard_set("new\nbytes");
    try screen.pick("field_paste");
    try testing.expectEqualStrings("start new\nbytes", screen.app.composer.text());
    try screen.undo();
    try testing.expectEqualStrings("start ø", screen.app.composer.text());
}

test "field menu: a large multiline paste uses the prompt chip" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const lines: [@import("../../pages/chat/composer/mention.zig").PASTE_LINES_MIN]u8 =
        @splat('\n');
    try screen.t.clipboard_set(&lines);
    try screen.open();
    try screen.pick("field_paste");
    const typed = screen.app.composer.text();
    try testing.expect(std.mem.find(u8, typed, "Pasted") != null);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const expanded = try screen.app.composer.send_text(arena.allocator());
    try testing.expect(std.mem.find(u8, expanded, &lines) != null);
}

test "field menu: Clear prompt is one edit and Undo restores the entire draft" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.paste("first\nsecond界");
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.settle();
    const edits = screen.app.composer.undo.undo_count();
    try screen.open();
    try screen.pick("field_clear");
    try testing.expectEqualStrings("", screen.app.composer.text());
    try testing.expectEqual(edits + 1, screen.app.composer.undo.undo_count());
    try screen.undo();
    try testing.expectEqualStrings("first\nsecond界", screen.app.composer.text());
    try screen.open();
    try screen.pick("field_copy");
    try testing.expectEqualStrings("界", screen.t.clipboard_text());
}

test "field menu: Insert file edits at the caret and requests files for this session" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.write_text("before !");
    try screen.t.press_key(.left, .{});
    try screen.t.press_key(.left, .{});
    try screen.settle();
    try screen.open();
    try screen.pick("field_mention");
    try testing.expectEqualStrings("before @ !", screen.app.composer.text());
    try testing.expectEqual(8, screen.app.composer.caret);
    try testing.expect(screen.app.mention.active);
    try testing.expectEqual(.find_files, screen.app.take_intent());
}

test "field menu: unavailable rows do not change an empty prompt or its clipboard" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.open();
    for ([_][]const u8{
        "field_cut", "field_copy", "field_paste", "field_select_all", "field_clear",
    }) |tag| {
        try screen.pick(tag);
        try testing.expect(screen.ctx.find_tag("field_menu") != null);
        try testing.expectEqualStrings("", screen.app.composer.text());
        try testing.expectEqualStrings("", screen.t.clipboard_text());
        try testing.expectEqual(0, screen.app.composer.undo.undo_count());
    }
}

test "field menu: Attach files and Dictate fire their actions when available" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();

    // Attach files triggers pick_files in pixel mode.
    try screen.open();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Attach files…") != null);
    try screen.pick("field_attach");
    try testing.expect(screen.ctx.find_tag("field_menu") == null);
    try testing.expect(screen.app.composer.pick_files);
    screen.app.composer.pick_files = false;

    // Dictate triggers mic_clicked when voice is idle.
    try screen.open();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Dictate") != null);
    try screen.pick("field_dictate");
    try testing.expect(screen.ctx.find_tag("field_menu") == null);
    try testing.expect(screen.app.composer.mic_clicked);
    screen.app.composer.mic_clicked = false;

    // Dictate is disabled when voice is off or decoding (transcribing).
    for ([_]@TypeOf(screen.app.composer.voice){ .off, .decoding }) |voice_state| {
        screen.app.composer.voice = voice_state;
        try screen.settle();
        try screen.open();
        try screen.pick("field_dictate");
        try testing.expect(screen.ctx.find_tag("field_menu") != null);
        try testing.expect(!screen.app.composer.mic_clicked);
        try screen.t.press_key(.escape, .{});
        try screen.settle();
    }
}

test "field menu: Escape and an outside press dismiss without passing through" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    screen.app.timeline.turn_status = .running;
    try screen.t.write_text("draft");
    try screen.settle();
    try screen.open();
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("field_menu") == null);
    try testing.expectEqual(.none, screen.app.take_intent());
    try screen.open();
    try screen.pick("send");
    try testing.expect(screen.ctx.find_tag("field_menu") == null);
    try testing.expectEqual(.none, screen.app.take_intent());
    try testing.expectEqual(screen.ctx.find_tag("prompt").?, screen.ctx.focus);
    try screen.t.write_text("!");
    try screen.settle();
    try testing.expectEqualStrings("draft!", screen.app.composer.text());
}

test "field menu: read-only timeline text cannot open the prompt menu" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.write_text("keep");
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.settle();
    try screen.right_click("timeline");
    try testing.expect(screen.ctx.find_tag("field_menu") == null);
    try testing.expectEqualStrings("keep", screen.app.composer.text());
    try testing.expectEqualStrings("", screen.t.clipboard_text());
}

test "field menu: all prompt rows draw above the unchanged page regions" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const regions = [_][]const u8{
        "prompt", "prompt_card", "composer_footer", "timeline", "main_tab",
    };
    var boxes: [regions.len]titan.metrics.Rect = undefined;
    for (regions, &boxes) |tag, *box| box.* = screen.ctx.box_of(screen.ctx.find_tag(tag).?).?;
    try screen.open();
    for (regions, boxes) |tag, box| {
        try testing.expectEqual(box, screen.ctx.box_of(screen.ctx.find_tag(tag).?).?);
    }
    for ([_][]const u8{
        "Cut",         "Copy",    "Paste",        "Select All",
        "Attach files…",
        "Insert file", "Dictate", "Clear prompt",
    }) |label| {
        try testing.expect(std.mem.find(u8, screen.t.recorded(), label) != null);
    }
}
