const std = @import("std");
const context = @import("context.zig");
const Id = @import("id.zig").Id;
const Metrics = @import("metrics.zig").Metrics;
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const FRAMES: []const Metrics = &.{
    .cells(60, 16),
    .pixels(.{ .width = 640, .height = 360 }, 1),
};
const avatars = @import("avatar.zig");

const Screen = struct {
    pub fn run(_: Screen, ctx: *context.Context) context.Error!void {
        const element = @import("element.zig");
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
        defer ctx.close();
        try avatars.avatar(ctx, @src(), .{ .initials = "AJ", .photo = @fromBackingInt(1) }, .{
            .tag = "avatar",
        });
        try avatars.avatar_group(ctx, @src(), &.{
            .{ .initials = "VA" }, .{}, .{ .initials = "BC" }, .{ .initials = "DE" },
        }, .{ .limit = 2, .size = .sm, .tag = "people" });
    }
};

test "ymui wave7 avatar: size, image fallback, overflow and no tab stop" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        _ = try driver.settle(ctx, Screen{});
        const box = ctx.box_of(ctx.find_tag("avatar").?).?;
        const group = ctx.box_of(ctx.find_tag("people").?).?;
        const pixel = frame.unit == .pixel;
        try equal(if (pixel) @as(f32, 28) else 4, box.width);
        try equal(if (pixel) @as(f32, 28) else 1, box.height);
        try equal(if (pixel) @as(f32, 74) else 11, group.width);
        const record = driver.recorded();
        const image = "image 0,0 28x28";
        try equal(pixel, std.mem.find(u8, record, image) != null);
        try equal(!pixel, std.mem.find(u8, record, "\"AJ\"") != null);
        try expect(std.mem.find(u8, record, "\"●\"") != null);
        try expect(std.mem.find(u8, record, "\"+2\"") != null);
        try expect(std.mem.find(u8, record, "\"BC\"") == null);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, Screen{});
        try equal(Id.none, ctx.focus);
    }
}
