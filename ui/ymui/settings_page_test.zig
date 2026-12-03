const std = @import("std");
const settings = @import("kit/settings_page.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const renderer = @import("renderer.zig");
const TextBuffer = @import("text_input.zig").TextBuffer;
const Testing = @import("testing.zig").Testing;
const SettingsRow = @import("kit/settings_row.zig");
const gpa = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;

const PAGES: []const settings.Page = &.{
    .{ .title = "General", .icon = .settings, .groups = .{ .first = 0, .end = 1 } },
    .{ .title = "Appearance", .icon = .layout_grid, .groups = .{ .first = 1, .end = 2 } },
};
const GROUPS: []const settings.Group = &.{
    .{
        .title = "Startup",
        .description = "What opens on launch.",
        .footer = "Applies next time.",
        .items = .{ .first = 0, .end = 1 },
    },
    .{
        .title = "Color",
        .items = .{ .first = 1, .end = 3 },
        .variant = .surface,
    },
};
const ITEMS: [3]settings.Item = .{
    .{ .title = "Open workspace", .description = "Restore the last workspace." },
    .{ .title = "Editor theme", .description = "Choose the editor colors." },
    .{ .title = "Preview theme", .description = "Choose the preview colors." },
};

const Screen = struct {
    query: TextBuffer,
    selection: settings.Selection = .{},
    content: settings.Content = .{ .draw = draw_control },
    result: settings.Result = .{},
    items: [ITEMS.len]settings.Item = ITEMS,
    disabled: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const model: settings.Model = .{
            .pages = PAGES,
            .groups = GROUPS,
            .items = &screen.items,
        };
        screen.result = try settings.new(&model, &screen.selection, &screen.query, &screen.content)
            .tag("prefs")
            .disabled(screen.disabled)
            .show(ctx, @src());
    }

    fn draw_control(
        _: *settings.Content,
        ctx: *context.Context,
        index: u32,
        disabled: bool,
    ) context.Error!void {
        const title = switch (index) {
            0 => "Yes",
            1 => "Light",
            2 => "Dark",
            else => unreachable,
        };
        _ = try element.label(ctx, @src(), title, .{ .color = if (disabled) .muted else .text });
    }
};

fn has(testing: *Testing, text: []const u8) bool {
    return std.mem.find(u8, testing.recorded(), text) != null;
}

fn reset_target(ctx: *context.Context) ?metrics.Point {
    const items = ctx.data.items;
    std.debug.assert(items.len <= ctx.options.elements_max);
    for (items) |data| {
        if (data.semantic != .button) continue;
        if (std.mem.eql(u8, ctx.event_text(data.label), SettingsRow.RESET_TIP)) {
            return ctx.box_of(data.id).?.center();
        }
    }
    return null;
}

// reference: src/gui/app_settings_nav.odin:281 (settings_nav: the page rail, a click shows
// its page)
test "ymui settings_page: record navigation, group copy and controls in cells and pixels" {
    for ([_]metrics.Metrics{ .cells(90, 28), .pixels(.{ .width = 900, .height = 500 }, 1) }) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, m);
        defer testing.deinit();
        var bytes: [32]u8 = undefined;
        var screen: Screen = .{ .query = .init(&bytes) };
        _ = try testing.settle(ctx, &screen);
        const page = ctx.box_of(ctx.find_tag("prefs.page.0").?).?;
        const detail = ctx.box_of(ctx.find_tag("prefs.detail").?).?;
        try expect(page.x + page.width < detail.x);
        for ([_][]const u8{ "Startup", "What opens on launch.", "Applies next time.", "Yes" }) |s| {
            try expect(has(&testing, s));
        }
        try expect(ctx.find_tag("prefs.item.0") != null);
        try equal(null, ctx.find_tag("prefs.item.1"));
        try testing.click_tag(ctx, "prefs.page.1");
        _ = try renderer.run_frame(ctx, &testing, &screen);
        try equal(1, screen.selection.page);
        try equalSlices(&.{.{ .page = 1 }}, screen.result.slice());
        _ = try testing.settle(ctx, &screen);
        try expect(has(&testing, "Editor theme"));
    }
}

const equalSlices = struct {
    fn compare(expected: []const settings.Event, actual: []const settings.Event) !void {
        try std.testing.expectEqualSlices(settings.Event, expected, actual);
    }
}.compare;

// reference: src/gui/app_settings_nav.odin:236 (set_search: matches across pages, Up/Down
// and Enter pick one)
test "ymui settings_page: search across pages, pick with keys or pointer and reset" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, .pixels(.{ .width = 900, .height = 500 }, 1));
    defer testing.deinit();
    var bytes: [32]u8 = undefined;
    var screen: Screen = .{ .query = .init(&bytes) };
    screen.items[2].dirty = true;
    _ = try testing.settle(ctx, &screen);
    try testing.click_tag(ctx, "prefs.search");
    try testing.paste("THEME");
    _ = try testing.settle(ctx, &screen);
    try equal(null, ctx.find_tag("prefs.page.0"));
    try expect(ctx.find_tag("prefs.match.1") != null);
    try expect(ctx.find_tag("prefs.match.2") != null);
    try testing.press_key(.down, .{});
    try testing.press_key(.enter, .{});
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equalSlices(&.{.{ .select_item = .{ .page = 1, .item = 2 } }}, screen.result.slice());
    _ = try testing.settle(ctx, &screen);
    try equal(null, ctx.find_tag("prefs.item.1"));
    try expect(ctx.find_tag("prefs.item.2") != null);
    try testing.click(reset_target(ctx).?);
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equalSlices(&.{.{ .reset = 2 }}, screen.result.slice());
    try expect(screen.items[2].dirty); // Only the caller can change the setting.
    try testing.click_tag(ctx, "prefs.match.1");
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equalSlices(&.{.{ .select_item = .{ .page = 1, .item = 1 } }}, screen.result.slice());
    try screen.query.set("not present");
    _ = try testing.settle(ctx, &screen);
    try expect(has(&testing, "No settings match"));
    try screen.query.set("");
    screen.disabled = true;
    _ = try testing.settle(ctx, &screen);
    try equal(null, reset_target(ctx));
    try testing.click_tag(ctx, "prefs.page.0");
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equal(1, screen.selection.page);
    try equal(0, screen.result.count);
}
