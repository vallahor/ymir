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
const paths = @import("breadcrumbs.zig");
const PARTS: []const paths.Part = &.{
    .{ .label = "Root", .tag = "root" },
    .{ .label = "Locked", .tag = "locked", .disabled = true },
    .{ .label = "Folder", .tag = "folder" },
    .{ .label = "File", .tag = "current" },
};
const Screen = struct {
    picked: ?u32 = null,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        if (try paths.breadcrumbs(ctx, @src(), PARTS, .{ .tag = "path" })) |at| screen.picked = at;
    }
};

test "ymui wave7 breadcrumbs: links focus and fire, but disabled and current parts do not" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        _ = try driver.settle(ctx, &screen);
        const pixel = frame.unit == .pixel;
        const box = ctx.box_of(ctx.find_tag("path").?).?;
        try equal(frame.control_height(.default), box.height);
        try expect(box.width > ctx.box_of(ctx.find_tag("root").?).?.width);
        try expect(std.mem.find(u8, driver.recorded(), "icon=chevron_right") != null);
        try driver.click_tag(ctx, "locked");
        _ = try driver.settle(ctx, &screen);
        try equal(null, screen.picked);
        try driver.click_tag(ctx, "current");
        _ = try driver.settle(ctx, &screen);
        try equal(null, screen.picked);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("root").?, ctx.focus);
        const ring = if (pixel) "kind=focus" else "\"Root\" underline";
        try expect(std.mem.find(u8, driver.recorded(), ring) != null);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("folder").?, ctx.focus);
        try driver.press_key(.enter, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(@as(?u32, 2), screen.picked);
        try driver.click_tag(ctx, "root");
        _ = try driver.settle(ctx, &screen);
        try equal(@as(?u32, 0), screen.picked);
    }
}
