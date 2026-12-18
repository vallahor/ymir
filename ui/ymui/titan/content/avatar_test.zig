const std = @import("std");
const context = @import("ymui").context;
const Id = @import("ymui").id.Id;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;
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
        const element = @import("ymui").element;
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
        const bands: usize = if (pixel) 28 else 0;
        try equal(bands, std.mem.count(u8, record, "image "));
        try equal(!pixel, std.mem.find(u8, record, "\"AJ\"") != null);
        try expect(std.mem.find(u8, record, "\"●\"") != null);
        try expect(std.mem.find(u8, record, "\"+2\"") != null);
        try expect(std.mem.find(u8, record, "\"BC\"") == null);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, Screen{});
        try equal(Id.none, ctx.focus);
    }
}

test "ymui wave8 avatar: the round mask excludes the corners at both densities" {
    const renderer = @import("ymui").renderer;
    const CircleBands = renderer.CircleBands;
    const Rect = @import("ymui").metrics.Rect;
    const box = Rect{ .x = 10, .y = 20, .width = 32, .height = 32 };
    for ([_]f32{ 1, 2 }) |density| {
        const bands = CircleBands.init(box, density);
        try equal(@as(u32, @intFromFloat(box.height * density)), bands.count);
        const top = bands.at(0);
        const center = bands.at(bands.count / 2);
        const bottom = bands.at(bands.count - 1);
        try expect(top.x > box.x and top.width < box.width / 2);
        try expect(center.width > 31);
        try equal(top.width, bottom.width);
        try equal(box.y, top.y);
        try equal(box.y + box.height, bottom.y + bottom.height);
        const clip: Rect = .{ .x = 26, .y = 20, .width = 16, .height = 32 };
        const part = renderer.intersection(clip, center);
        const uv: Rect = .{ .x = 0.25, .width = 0.5, .height = 1 };
        const sampled = renderer.crop_uv(uv, box, part);
        try equal(clip.x, part.x);
        try equal(0.5, sampled.x);
        try equal(0.5, sampled.y);
        try equal(part.width / 64, sampled.width);
        try equal(part.height / 32, sampled.height);
        for (1..bands.count) |row| {
            const prior = bands.at(@intCast(row - 1));
            try equal(prior.y + prior.height, bands.at(@intCast(row)).y);
        }
    }
}
