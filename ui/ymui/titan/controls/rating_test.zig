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
const stars = @import("rating.zig");
const Screen = struct {
    value: u8 = 2,
    options: stars.RatingOptions = .{ .tag = "rating" },

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try stars.rating(ctx, @src(), &screen.value, screen.options);
    }
};

test "ymui wave7 rating: click, clear, keys, read-only, and measured stars" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        _ = try driver.settle(ctx, &screen);
        const id = ctx.find_tag("rating").?;
        const box = ctx.box_of(id).?;
        const pixel = frame.unit == .pixel;
        try equal(if (pixel) @as(f32, 110) else 10, box.width);
        try equal(if (pixel) @as(f32, 22) else 1, box.height);
        try expect(std.mem.find(u8, driver.recorded(), "\"★\"") != null);
        try expect(std.mem.find(u8, driver.recorded(), "\"☆\"") != null);
        try driver.click(box.center());
        _ = try driver.settle(ctx, &screen);
        try equal(3, screen.value);
        try equal(id, ctx.focus);
        try driver.click(box.center());
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.value);
        try driver.press_key(.escape, .{});
        _ = try driver.settle(ctx, &screen);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        const ring = if (pixel) "kind=focus" else "\"☆\" underline";
        try expect(std.mem.find(u8, driver.recorded(), ring) != null);
        try driver.press_key(.end, .{});
        try driver.press_key(.left, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(4, screen.value);
        screen.options.read_only = true;
        _ = try driver.settle(ctx, &screen);
        try driver.click(box.center());
        try driver.press_key(.home, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(4, screen.value);
        try equal(Id.none, ctx.focus);
    }
}
