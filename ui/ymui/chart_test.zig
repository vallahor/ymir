const std = @import("std");
const chart = @import("chart.zig");
const context = @import("context.zig");
const Metrics = @import("metrics.zig").Metrics;
const Testing = @import("testing.zig").Testing;

const Screen = struct {
    pub fn run(_: Screen, ctx: *context.Context) chart.Error!void {
        try chart.chart(ctx, @src(), .{ .line = &.{.{ .y = &.{ 1, 3, 2 } }} }, .{
            .tag = "line-chart",
        });
    }
};

test "ymui chart: line records its geometry in cells and pixels" {
    for ([_]Metrics{ .cells(40, 20), .pixels(.{ .width = 400, .height = 300 }, 1) }) |m| {
        const gpa = std.testing.allocator;
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, m);
        defer testing.deinit();
        _ = try testing.settle(ctx, Screen{});
        const record = testing.recorded();
        try std.testing.expect(std.mem.find(u8, record, "shape ") != null);
        try std.testing.expect(std.mem.find(u8, record, "polyline") != null);
        try std.testing.expectEqual(1, ctx.canvas.shapes.items.len);
        try std.testing.expectEqual(3, ctx.canvas.shapes.items[0].points.len);
        try std.testing.expect(ctx.find_tag("line-chart") != null);
    }
}
