const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;
const toggle = @import("toggle.zig");

const Sample = struct {
    on: bool = false,
    disabled: bool = false,
    selection: toggle.Selection = .{ .single = null },

    pub fn run(sample: *Sample, ctx: *context.Context) context.Error!void {
        _ = try toggle.toggle_button(ctx, @src(), .{ .text = "Bold" }, &sample.on, .{
            .tag = "bold",
            .disabled = sample.disabled,
        });
        _ = try toggle.toggle_group(ctx, @src(), &sample.selection, &.{
            .{ .face = .{ .text = "A" }, .tag = "a" },
            .{ .face = .{ .text = "B" }, .tag = "b", .disabled = true },
            .{ .face = .{ .icon = .{ .glyph = .check, .label = "C" } }, .tag = "c" },
        }, .{ .tag = "group" });
    }
};

test "ymui toggle: button geometry and click, Enter, Space and disabled paths" {
    const gpa = std.testing.allocator;
    for (
        [_]metrics.Metrics{ .cells(40, 10), .pixels(.{ .width = 320, .height = 160 }, 1) },
        [_]metrics.Rect{
            .{ .x = 0, .y = 0, .width = 6, .height = 1 },
            .{ .x = 0, .y = 0, .width = 40, .height = 22 },
        },
    ) |frame_metrics, expected| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var sample: Sample = .{};
        _ = try view.settle(ctx, &sample);
        const id = ctx.find_tag("bold").?;
        try std.testing.expectEqual(expected, ctx.box_of(id).?);
        const group = ctx.box_of(ctx.find_tag("group").?).?;
        const last = ctx.box_of(ctx.find_tag("c").?).?;
        try std.testing.expectEqual(group.y, last.y);
        try std.testing.expectEqual(group.x + group.width, last.x + last.width);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Bold\"") != null);
        try view.click_tag(ctx, "bold");
        _ = try view.settle(ctx, &sample);
        try std.testing.expect(sample.on);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &sample);
        try std.testing.expect(!sample.on);
        try view.type_char(' ');
        _ = try view.settle(ctx, &sample);
        try std.testing.expect(sample.on);
        sample.disabled = true;
        _ = try view.settle(ctx, &sample);
        try view.click_tag(ctx, "bold");
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &sample);
        try std.testing.expect(sample.on);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &sample);
        try std.testing.expectEqual(ctx.find_tag("a").?, ctx.focus);
    }
}

test "ymui toggle: groups replace or combine selections and skip a disabled item" {
    const gpa = std.testing.allocator;
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, .cells(40, 10));
    defer view.deinit();
    var sample: Sample = .{};
    _ = try view.settle(ctx, &sample);
    try view.click_tag(ctx, "a");
    _ = try view.settle(ctx, &sample);
    try std.testing.expectEqual(@as(?u5, 0), sample.selection.single);
    try view.press_key(.enter, .{});
    _ = try view.settle(ctx, &sample);
    try std.testing.expectEqual(@as(?u5, 0), sample.selection.single);
    try view.click_tag(ctx, "b");
    _ = try view.settle(ctx, &sample);
    try std.testing.expectEqual(@as(?u5, 0), sample.selection.single);
    // A click outside an enabled control clears focus. Start traversal from A.
    try view.click_tag(ctx, "a");
    _ = try view.settle(ctx, &sample);
    try view.press_key(.tab, .{});
    _ = try view.settle(ctx, &sample);
    try std.testing.expectEqual(ctx.find_tag("c").?, ctx.focus);
    try view.type_char(' ');
    _ = try view.settle(ctx, &sample);
    try std.testing.expectEqual(@as(?u5, 2), sample.selection.single);
    sample.selection = .{ .multiple = 4 };
    try view.click_tag(ctx, "a");
    _ = try view.settle(ctx, &sample);
    try std.testing.expectEqual(5, sample.selection.multiple);
    try view.press_key(.enter, .{});
    _ = try view.settle(ctx, &sample);
    try std.testing.expectEqual(4, sample.selection.multiple);
}
