const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const marker = @import("marker.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Screen = struct {
    disabled: bool = false,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        try marker.marker(ctx, @src(), "Busy", .{
            .tag = "busy",
            .tone = .warning,
            .disabled = screen.disabled,
        });
    }
};

fn geometry(frame_metrics: metrics.Metrics, width: f32, height: f32) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    _ = try setup.settle(ctx, Screen{});
    const box = ctx.box_of(ctx.find_tag("busy").?).?;
    try std.testing.expectEqual(width, box.width);
    try std.testing.expectEqual(height, box.height);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "color=warning \"Busy\"") != null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"●\"") != null);
    try setup.press_key(.tab, .{});
    _ = try setup.settle(ctx, Screen{ .disabled = true });
    try std.testing.expectEqual(@as(@TypeOf(ctx.focus), .none), ctx.focus);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "color=faint \"Busy\"") != null);
}

test "ymui marker: inline tone and geometry in cells" {
    try geometry(.cells(40, 12), 6, 1);
}

test "ymui marker: inline tone and geometry in pixels" {
    const pixels: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
    try geometry(pixels, 48, 16);
}
