const std = @import("std");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const toggle = @import("toggle_widget.zig");

const Sample = struct {
    on: bool = false,
    disabled: bool = false,
    italic: bool = false,

    pub fn run(sample: *Sample, ctx: *context.Context) context.Error!void {
        _ = try toggle.toggle_button(ctx, @src(), .{ .text = "Bold" }, &sample.on, .{
            .tag = "bold",
            .disabled = sample.disabled,
        });
        _ = try toggle.toggle_button(ctx, @src(), .{
            .icon = .{ .glyph = .check, .label = "Italic" },
        }, &sample.italic, .{ .tag = "italic" });
    }
};

test "ymui toggle: button geometry and click, Enter, Space and disabled paths" {
    const gpa = std.testing.allocator;
    for (
        [_]metrics.Metrics{ .cells(40, 10), .pixels(.{ .width = 320, .height = 160 }, 1) },
        [_]metrics.Rect{
            .{ .x = 0, .y = 0, .width = 6, .height = 1 },
            .{ .x = 0, .y = 0, .width = 44, .height = 22 },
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
        try std.testing.expectEqual(ctx.find_tag("italic").?, ctx.focus);
    }
}
