const std = @import("std");
const context = @import("ymui").context;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const FRAMES: []const Metrics = &.{
    .cells(60, 16),
    .pixels(.{ .width = 640, .height = 360 }, 1),
};
const steps = @import("stepper.zig");
const ITEMS: []const steps.Step = &.{
    .{ .label = "Start", .tag = "start" },
    .{ .label = "Review", .icon = .eye, .tag = "review", .disabled = true },
    .{ .label = "Finish", .tag = "finish" },
};

const Screen = struct {
    current: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try steps.stepper(ctx, @src(), &screen.current, ITEMS, .{
            .interactive = true,
            .orientation = .vertical,
        });
    }
};

test "ymui wave7 stepper: vertical steps, completion, click and keyboard navigation" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        _ = try driver.settle(ctx, &screen);
        const start = ctx.box_of(ctx.find_tag("start").?).?;
        const finish = ctx.box_of(ctx.find_tag("finish").?).?;
        const height = frame.control_height(.medium);
        try equal(height, start.height);
        try equal(2 * (height + frame.gap(.xs)), finish.y - start.y);
        try expect(std.mem.find(u8, driver.recorded(), "icon=eye") != null);
        try driver.click_tag(ctx, "review");
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.current);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("start").?, ctx.focus);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("finish").?, ctx.focus);
        try driver.press_key(.enter, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.current);
        try expect(std.mem.find(u8, driver.recorded(), "icon=check") != null);
        try driver.click_tag(ctx, "start");
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.current);
    }
}
