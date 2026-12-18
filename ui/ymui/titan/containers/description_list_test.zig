const std = @import("std");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const list = @import("description_list.zig");

const Screen = struct {
    stacked: bool = false,
    disabled: bool = false,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        try list.description_list(ctx, @src(), &.{
            .{ .label = "Name", .value = "Alpha" },
            .{ .label = "Version", .value = "Beta", .copy = .{ .tag = "copy_beta" } },
        }, .{
            .tag = "details",
            .layout = if (screen.stacked) .stacked else .horizontal,
            .disabled = screen.disabled,
        });
    }
};

test "ymui description_list: stack or align rows and copy only an opted-in value" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        _ = try view.settle(ctx, Screen{});
        const horizontal = ctx.box_of(ctx.find_tag("copy_beta").?).?;
        try std.testing.expect(horizontal.x > 7 * frame_metrics.line / 2);
        const alpha_x: f32 = if (frame_metrics.unit == .cell) 8 else 57;
        var expected: [48]u8 = undefined;
        const text = try std.mem.print(&expected, "text {d},0", .{alpha_x});
        try std.testing.expect(std.mem.find(u8, view.recorded(), text) != null);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, Screen{});
        try std.testing.expectEqual(ctx.find_tag("copy_beta").?, ctx.focus);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, Screen{});
        try std.testing.expectEqualStrings("Beta", view.clipboard_text());
        _ = try view.settle(ctx, Screen{ .stacked = true, .disabled = true });
        const stacked = ctx.box_of(ctx.find_tag("copy_beta").?).?;
        try std.testing.expect(stacked.x < horizontal.x);
        try std.testing.expect(stacked.y > horizontal.y);
        try view.clipboard_set("untouched");
        try view.click_tag(ctx, "copy_beta");
        _ = try view.settle(ctx, Screen{ .stacked = true, .disabled = true });
        try std.testing.expectEqualStrings("untouched", view.clipboard_text());
    }
}
