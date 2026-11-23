const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const image = @import("image.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Screen = struct {
    loading: bool = false,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        _ = try image.image(ctx, @src(), .{
            .tag = "image",
            .alt = "Photo",
            .loading = screen.loading,
        });
    }
};

fn geometry(frame_metrics: metrics.Metrics) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    _ = try setup.settle(ctx, Screen{});
    const box = ctx.box_of(ctx.find_tag("image").?).?;
    try std.testing.expectEqual(frame_metrics.line * 8, box.width);
    try std.testing.expectEqual(frame_metrics.line * 3, box.height);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"Photo\"") != null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "image ") == null);
    _ = try setup.settle(ctx, Screen{ .loading = true });
    try std.testing.expectEqual(box, ctx.box_of(ctx.find_tag("image").?).?);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"Loading image\"") != null);
}

test "ymui image: missing source and placeholder in cells" {
    try geometry(.cells(40, 12));
}

test "ymui image: missing source and placeholder in pixels" {
    try geometry(.pixels(.{ .width = 320, .height = 200 }, 1));
}

test "ymui image: fit contains, crops or stretches the source" {
    const source: metrics.Size = .{ .width = 120, .height = 60 };
    const view: metrics.Size = .{ .width = 60, .height = 60 };
    const contain = image.placement(view, source, .contain).?;
    const cover = image.placement(view, source, .cover).?;
    const stretch = image.placement(view, source, .stretch).?;
    const centered: metrics.Rect = .{ .x = 0, .y = 15, .width = 60, .height = 30 };
    const crop: metrics.Rect = .{ .x = 0.25, .y = 0, .width = 0.5, .height = 1 };
    const full_source: metrics.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try std.testing.expectEqual(centered, contain.box);
    try std.testing.expectEqual(stretch.box, cover.box);
    try std.testing.expectEqual(crop, cover.uv);
    try std.testing.expectEqual(full_source, stretch.uv);
    try std.testing.expectEqual(null, image.placement(view, .{ .width = 0, .height = 60 }, .cover));
}
