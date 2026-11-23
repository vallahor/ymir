const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const bubble = @import("bubble.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Screen = struct {
    pub fn run(_: Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        defer element.box_end(ctx);
        const user = try bubble.bubble_begin(ctx, @src(), .{
            .tag = "user",
            .side = .user,
            .tail = true,
        });
        _ = try element.label(ctx, @src(), "OK", .{ .wrap = .none });
        try bubble.bubble_end(ctx, user);
        const first = try bubble.bubble_begin(ctx, @src(), .{
            .tag = "first",
            .run = .first,
            .tail = true,
        });
        _ = try element.label(ctx, @src(), "Yes", .{ .wrap = .none });
        try bubble.bubble_end(ctx, first);
        const last = try bubble.bubble_begin(ctx, @src(), .{ .tag = "last", .run = .last });
        _ = try element.label(ctx, @src(), "Yes", .{ .wrap = .none });
        try bubble.bubble_end(ctx, last);
    }
};

fn geometry(frame_metrics: metrics.Metrics, width: f32, height: f32) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    _ = try setup.settle(ctx, Screen{});
    const user = ctx.box_of(ctx.find_tag("user").?).?;
    try std.testing.expectEqual(width, user.width);
    try std.testing.expectEqual(height, user.height);
    try std.testing.expectEqual(frame_metrics.size.width, user.x + user.width);
    const first = ctx.box_of(ctx.find_tag("first").?).?;
    const last = ctx.box_of(ctx.find_tag("last").?).?;
    try std.testing.expectEqual(0, first.x);
    try std.testing.expectEqual(first.y + first.height, last.y);
    try std.testing.expect(first.height <= height);
    const record = setup.recorded();
    try std.testing.expect(std.mem.find(u8, record, "radius=bubble tag=user") != null);
    try std.testing.expect(std.mem.find(u8, record, "radius=inner tag=first") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"◢\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"◣\"") == null);
}

test "ymui bubble: frame, side, group and tail in cells" {
    try geometry(.cells(40, 14), 4, 3);
}

test "ymui bubble: frame, side, group and tail in pixels" {
    try geometry(.pixels(.{ .width = 320, .height = 200 }, 1), 32, 24);
}
