const std = @import("std");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const command = @import("ymui").command;
const renderer = @import("ymui").renderer;
const shimmer = @import("shimmer.zig");

const Screen = struct {
    direction: shimmer.Direction = .right,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        const motion: shimmer.Motion = .{
            .period_ms = 660,
            .band_lines = 2,
            .direction = screen.direction,
        };
        try shimmer.shimmer_text(ctx, @src(), "Loading", .{
            .label = .{ .tag = "label", .wrap = .none },
            .motion = motion,
        });
        try shimmer.shimmer_box(ctx, @src(), .{
            .tag = "box",
            .size = .{ .width = 12 * ctx.metrics.line, .height = 2 * ctx.metrics.line },
            .radius = .none,
            .motion = motion,
        });
    }
};

fn phase(commands: []const command.Command, commands_max: u32) ?f32 {
    std.debug.assert(commands.len <= commands_max);
    for (commands) |item| {
        if (item.kind == .custom and item.kind.custom == .shimmer) {
            return item.kind.custom.shimmer.sweep.phase;
        }
    }
    return null;
}

fn shine_box(frame: command.Frame, commands_max: u32) ?metrics.Rect {
    std.debug.assert(frame.commands.len <= commands_max);
    for (frame.commands) |*item| {
        if (item.kind != .rectangle) continue;
        const data = frame.user_data(item) orelse continue;
        if (data.color == .hover) return item.box;
    }
    return null;
}

test "ymui shimmer: labels and boxes sweep both ways and stop for reduced motion" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        view.clock_ms = 165;
        const frame = try renderer.run_frame(ctx, &view, Screen{});
        const forward_phase = phase(frame.commands, ctx.options.commands_max);
        try std.testing.expectEqual(@as(?f32, 0.25), forward_phase);
        try std.testing.expectEqual(@as(?u64, 198), frame.wake_at_ms);
        const base = ctx.box_of(ctx.find_tag("box").?).?;
        const label = ctx.box_of(ctx.find_tag("label").?).?;
        const left = shine_box(frame, ctx.options.commands_max).?;
        try std.testing.expectEqual(12 * frame_metrics.line, base.width);
        try std.testing.expectEqual(2 * frame_metrics.line, base.height);
        const label_width: f32 = if (frame_metrics.unit == .cell) 7 else 56;
        try std.testing.expectEqual(label_width, label.width);
        try std.testing.expectEqual(base.height, left.height);
        try std.testing.expect(left.x >= base.x);
        try std.testing.expect(left.x + left.width <= base.x + base.width);
        view.clock_ms = 165;
        const reverse = try renderer.run_frame(ctx, &view, Screen{ .direction = .left });
        const reverse_phase = phase(reverse.commands, ctx.options.commands_max);
        try std.testing.expectEqual(@as(?f32, 0.75), reverse_phase);
        try std.testing.expect(shine_box(reverse, ctx.options.commands_max).?.x > left.x);
        ctx.reduce_motion = true;
        const still = try renderer.run_frame(ctx, &view, Screen{});
        try std.testing.expectEqual(null, phase(still.commands, ctx.options.commands_max));
        try std.testing.expectEqual(null, still.wake_at_ms);
        try std.testing.expect(shine_box(still, ctx.options.commands_max) == null);
        try std.testing.expectEqual(base, ctx.box_of(ctx.find_tag("box").?).?);
    }
}
