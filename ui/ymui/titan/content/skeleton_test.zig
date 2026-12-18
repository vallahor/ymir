const std = @import("std");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const renderer = @import("ymui").renderer;
const skeleton = @import("skeleton.zig");

const Screen = struct {
    pub fn run(_: Screen, ctx: *context.Context) context.Error!void {
        try skeleton.skeleton(ctx, @src(), .{ .lines = .{ .width = 10 } }, .{ .tag = "lines" });
        try skeleton.skeleton(ctx, @src(), .{ .circle = 3 }, .{ .tag = "circle" });
        try skeleton.skeleton(ctx, @src(), .{ .block = .{ .width = 4, .height = 2 } }, .{
            .tag = "block",
            .tone = .secondary,
            .animated = false,
        });
    }
};

test "ymui skeleton: lines shorten, the circle is round, and a static block does not shine" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        view.clock_ms = 495;
        const frame = try renderer.run_frame(ctx, &view, Screen{});
        const lines = ctx.box_of(ctx.find_tag("lines").?).?;
        const circle = ctx.box_of(ctx.find_tag("circle").?).?;
        const line = frame_metrics.line;
        try std.testing.expectEqual(10 * line, lines.width);
        const lines_height = 3 * @max(1, line / 2) + 2 * frame_metrics.gap(.sm);
        try std.testing.expectEqual(lines_height, lines.height);
        try std.testing.expectEqual(3 * line, circle.width);
        try std.testing.expectEqual(circle.width, circle.height);
        const block_id = ctx.find_tag("block").?;
        const block = ctx.box_of(block_id).?;
        try std.testing.expectEqual(4 * line, block.width);
        try std.testing.expectEqual(2 * line, block.height);
        try std.testing.expect(frame.wake_at_ms != null);
        var circle_seen = false;
        var short_seen = false;
        var bands: u32 = 0;
        std.debug.assert(frame.commands.len <= ctx.options.commands_max);
        for (frame.commands) |*item| {
            if (item.kind != .rectangle) continue;
            const data = frame.user_data(item) orelse continue;
            if (data.id == ctx.find_tag("circle").?) {
                circle_seen = true;
                if (frame_metrics.unit == .pixel) {
                    try std.testing.expectEqual(circle.width / 2, item.kind.rectangle.radius);
                }
            }
            if (data.color == .raised and item.box.width == 6.5 * line) short_seen = true;
            if (data.color == .hover) bands += 1;
        }
        try std.testing.expect(circle_seen and short_seen);
        try std.testing.expectEqual(4, bands); // Three lines and one circle. Not the block.
    }
}
