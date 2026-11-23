const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const message = @import("message.zig");
const bubble = @import("bubble.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Screen = struct {
    picked: *?u32,
    disabled: bool = false,
    run_part: bubble.Run = .single,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        const frame = try message.message_begin(ctx, @src(), .{
            .tag = "message",
            .author = "Rae",
            .time = "09:14",
            .status = .failed,
            .run = screen.run_part,
            .avatar_width = 2 * ctx.metrics.gap(.md),
            .actions = &.{.{ .label = "Copy", .tag = "copy" }},
            .disabled = screen.disabled,
        });
        if (frame.avatar) _ = try element.label(ctx, @src(), "R", .{ .tag = "avatar" });
        try message.message_body(ctx, frame);
        _ = try element.label(ctx, @src(), "Body", .{ .tag = "body", .wrap = .none });
        screen.picked.* = try message.message_end(ctx, frame);
    }
};

fn geometry(frame_metrics: metrics.Metrics, x: f32, y: f32) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    var picked: ?u32 = null;
    _ = try setup.settle(ctx, Screen{ .picked = &picked });
    const body = ctx.box_of(ctx.find_tag("body").?).?;
    try std.testing.expectEqual(x, body.x);
    try std.testing.expectEqual(y, body.y);
    const record = setup.recorded();
    try std.testing.expect(std.mem.find(u8, record, "\"Rae\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"09:14\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "color=danger \"Failed\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"Copy\"") == null);
    _ = try setup.settle(ctx, Screen{ .picked = &picked, .run_part = .middle });
    try std.testing.expectEqual(x, ctx.box_of(ctx.find_tag("body").?).?.x);
    try std.testing.expect(ctx.find_tag("avatar") == null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"Rae\"") == null);
}

test "ymui message: the geometry and grouped header in cells" {
    try geometry(.cells(40, 14), 3, 1);
}

test "ymui message: the geometry and grouped header in pixels" {
    try geometry(.pixels(.{ .width = 320, .height = 200 }, 1), 24, 18);
}

test "ymui message: hover shows actions without moving the row and a click fires" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(40, 14));
    defer setup.deinit();
    var picked: ?u32 = null;
    const screen: Screen = .{ .picked = &picked };
    _ = try setup.settle(ctx, screen);
    const original = ctx.box_of(ctx.find_tag("message").?).?;
    try setup.move_to(ctx, "body");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(original, ctx.box_of(ctx.find_tag("message").?).?);
    try setup.click_tag(ctx, "copy");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(@as(?u32, 0), picked);
    _ = try setup.settle(ctx, Screen{ .picked = &picked, .disabled = true });
    try std.testing.expectEqual(null, picked);
    try std.testing.expect(ctx.find_tag("copy") == null);
}

test "ymui message: Tab reveals actions and Enter activates the focused action" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(40, 14));
    defer setup.deinit();
    var picked: ?u32 = null;
    const screen: Screen = .{ .picked = &picked };
    _ = try setup.settle(ctx, screen);
    try setup.press_key(.tab, .{});
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(ctx.find_tag("message").?, ctx.focus);
    try std.testing.expect(ctx.find_tag("copy") != null);
    try setup.press_key(.tab, .{});
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(ctx.find_tag("copy").?, ctx.focus);
    try setup.press_key(.enter, .{});
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(@as(?u32, 0), picked);
}
