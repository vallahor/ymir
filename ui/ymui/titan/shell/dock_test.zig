const std = @import("std");
const dock = @import("kit_dock.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const Screen = struct {
    layout: dock.Layout = .{},
    content: dock.Content = .{ .draw = panel },
    disabled: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try dock.dock(ctx, @src(), &screen.layout, .{
            .center = &.{ "Editor", "Preview" },
            .left = &.{"Files"},
            .right = &.{ "Tasks", "Notes" },
            .bottom = &.{"Log"},
        }, &screen.content, .{ .tag = "dock", .disabled = screen.disabled });
    }

    fn panel(
        _: *dock.Content,
        ctx: *context.Context,
        region: dock.Region,
        index: u32,
        disabled: bool,
    ) context.Error!void {
        const title = switch (region) {
            .left => "Files panel",
            .right => if (index == 0) "Tasks panel" else "Notes panel",
            .center => if (index == 0) "Editor panel" else "Preview panel",
            .bottom => "Log panel",
        };
        _ = try element.label(ctx, @src(), title, .{ .color = if (disabled) .muted else .text });
    }
};

fn box(ctx: *context.Context, tag: []const u8) metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag).?).?;
}

fn recorded(testing: *Testing, text: []const u8) bool {
    return std.mem.find(u8, testing.recorded(), text) != null;
}

test "ymui dock: record panes and styled tabs in cells and pixels" {
    for ([_]metrics.Metrics{ .cells(100, 28), .pixels(.{ .width = 800, .height = 480 }, 1) }) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, m);
        defer testing.deinit();
        var screen: Screen = .{};
        _ = try testing.settle(ctx, &screen);
        const left = box(ctx, "dock.left");
        const right = box(ctx, "dock.right");
        const center = box(ctx, "dock.center");
        const bottom = box(ctx, "dock.bottom");
        const seam = box(ctx, "dock.left.divider");
        try equal(left.x + left.width, seam.x);
        try equal(seam.x + seam.width, center.x);
        try equal(center.x + center.width, box(ctx, "dock.right.divider").x);
        try equal(center.width, bottom.width);
        try equal(left.height, right.height);
        try equal(center.y + center.height, box(ctx, "dock.bottom.divider").y);
        try expect(recorded(&testing, "color=splitter"));
        try expect(recorded(&testing, "Editor panel"));
        try expect(recorded(&testing, "Log panel"));
        try expect(!recorded(&testing, "Preview panel"));
    }
}

test "ymui dock: resize, switch tabs, hide every edge and restore the saved value" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, .cells(100, 28));
    defer testing.deinit();
    var screen: Screen = .{};
    _ = try testing.settle(ctx, &screen);
    const seam = box(ctx, "dock.left.divider");
    try testing.press_key(.tab, .{});
    _ = try testing.settle(ctx, &screen);
    try equal(ctx.find_tag("dock.left.divider").?, ctx.focus);
    try testing.press_key(.right, .{});
    _ = try testing.settle(ctx, &screen);
    try equal(seam.x + 1, box(ctx, "dock.left.divider").x);
    try testing.click_tag(ctx, "dock.right.tabs.1");
    _ = try testing.settle(ctx, &screen);
    try equal(1, screen.layout.right.active);
    try expect(recorded(&testing, "Notes panel"));
    const saved = screen.layout;
    const saved_width = box(ctx, "dock.right").width;
    for (std.enums.values(dock.Edge)) |edge| screen.layout.set_visible(edge, false);
    _ = try testing.settle(ctx, &screen);
    for ([_][]const u8{ "dock.left", "dock.right", "dock.bottom" }) |tag| {
        try equal(null, ctx.find_tag(tag));
    }
    try equal(100, box(ctx, "dock.center").width);
    screen.layout = saved;
    _ = try testing.settle(ctx, &screen);
    try equal(saved_width, box(ctx, "dock.right").width);
    try expect(recorded(&testing, "Notes panel"));
    screen.disabled = true;
    _ = try testing.settle(ctx, &screen);
    try testing.click_tag(ctx, "dock.right.tabs.0");
    try testing.press_key(.left, .{});
    _ = try testing.settle(ctx, &screen);
    try equal(saved, screen.layout);
}
