//! File choices through rendered rows and the app's normal composer input path.

const std = @import("std");
const ymui = @import("ymui");
const app_file = @import("app.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Testing = ymui.testing.Testing;
const Point = ymui.metrics.Point;

// The server can return a superset. The visible row, not the source index, is selected.
const paths = [_][]const u8{
    "other", "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f eight", "f9",
};

const Screen = struct {
    app: app_file.App,
    ctx: *ymui.Context,
    renderer: Testing,

    fn init(screen: *Screen) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_sessions(&.{.{ .id = "s", .title = "Files", .status = .idle }});
        try screen.app.set_current("s");
        screen.app.focus = .composer;
        screen.ctx = try ymui.Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.renderer = .init(gpa, .pixels(.{ .width = 1100, .height = 700 }, 1));
        errdefer screen.renderer.deinit();
        try screen.settle();
        try screen.renderer.write_text("see @f");
        try screen.settle();
        try testing.expectEqual(app_file.Intent.find_files, screen.app.take_intent());
        screen.app.mention.asked = true;
        try screen.app.mention.set_paths(gpa, "f", &paths);
        try screen.settle();
        // Up from the first wraps to the last: the eight visible rows now start at f2.
        try screen.renderer.press_key(.up, .{});
        try screen.settle();
        try testing.expectEqual(9, screen.app.mention.cursor);
    }

    fn deinit(screen: *Screen) void {
        screen.renderer.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.renderer.settle(screen.ctx, &screen.app);
    }

    fn selected(screen: *const Screen) !Point {
        return Testing.center_of(screen.ctx, "mention_selected");
    }

    fn expect_regions(screen: *Screen) !void {
        const frame = screen.renderer.recorded();
        const tags = [_][]const u8{
            "tag=session_0", "tag=main_tab", "tag=prompt_card", "tag=send",
        };
        for (tags) |tag| {
            try testing.expect(std.mem.find(u8, frame, tag) != null);
        }
    }
};

test "app mention pointer: hover keeps the scrolled window still and Enter takes that file" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const last = try screen.selected();
    const pitch = screen.ctx.metrics.line + screen.ctx.metrics.gap(.menu_row_gap);
    const row: Point = .{ .x = last.x, .y = last.y - 6 * pitch };
    try screen.renderer.push(.{ .motion = .{ .position = row } });
    try screen.settle();
    try testing.expectEqual(3, screen.app.mention.cursor);
    try testing.expectEqual(row, try screen.selected());
    try testing.expectEqualStrings("see @f", screen.app.composer.text());
    try screen.expect_regions();
    try screen.renderer.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("see @f3", screen.app.composer.text());
    try testing.expect(!screen.app.mention.visible());
}

test "app mention pointer: a click quotes the scrolled file as one undoable composer edit" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const last = try screen.selected();
    const row: Point = .{ .x = last.x, .y = last.y - screen.ctx.metrics.line };
    // No prior motion. The click must not take the keyboard's selected row.
    try screen.renderer.click(row);
    try screen.settle();
    const edited = "see @\"f eight\"";
    try testing.expectEqualStrings(edited, screen.app.composer.text());
    try testing.expectEqual(edited.len, screen.app.composer.caret);
    try testing.expectEqual(.composer, screen.app.focus);
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    try testing.expect(screen.ctx.find_tag("mention_selected") == null);
    try screen.expect_regions();
    try screen.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'z',
        .mods = .{ .ctrl = true },
    } });
    try screen.settle();
    try testing.expectEqualStrings("see @f", screen.app.composer.text());
}

test "app mention pointer: padding and a non-left press do not take a file" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const id = screen.ctx.find_tag("mention") orelse return error.TagNotFound;
    const card = screen.ctx.box_of(id) orelse return error.TagNotFound;
    const padding: Point = .{ .x = card.x + 1, .y = card.y + 1 };
    try screen.renderer.push(.{ .motion = .{ .position = padding } });
    try screen.renderer.click(padding);
    const last = try screen.selected();
    try screen.renderer.push(.{ .mouse = .{
        .button = .right,
        .action = .press,
        .position = .{ .x = last.x, .y = last.y - screen.ctx.metrics.line },
    } });
    try screen.settle();
    try testing.expectEqual(last, try screen.selected());
    try testing.expectEqualStrings("see @f", screen.app.composer.text());
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
}
