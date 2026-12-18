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
const pages = @import("pagination.zig");
const Screen = struct {
    page: u32 = 2,
    count: u32 = 10,
    options: pages.PaginationOptions = .{ .tag = "pages", .visible = 3 },

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try pages.pagination(ctx, @src(), &screen.page, screen.count, screen.options);
    }
};

test "ymui wave7 pagination: bounded links, ends, compact mode and disabled input" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        _ = try driver.settle(ctx, &screen);
        const page = ctx.box_of(ctx.find_tag("pages.2").?).?;
        const previous = ctx.box_of(ctx.find_tag("pages.previous").?).?;
        try equal(frame.control_height(.medium), page.height);
        try expect(page.x > previous.x + previous.width);
        try expect(std.mem.find(u8, driver.recorded(), "color=selection") != null);
        try equal(null, ctx.find_tag("pages.0"));
        try driver.click_tag(ctx, "pages.3");
        _ = try driver.settle(ctx, &screen);
        try equal(3, screen.page);
        try expect(ctx.find_tag("pages.4") != null);
        try driver.press_key(.end, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(9, screen.page);
        try driver.click_tag(ctx, "pages.next");
        _ = try driver.settle(ctx, &screen);
        try equal(9, screen.page);
        screen.options.compact = true;
        _ = try driver.settle(ctx, &screen);
        try expect(std.mem.find(u8, driver.recorded(), "\"10 / 10\"") != null);
        try equal(null, ctx.find_tag("pages.9"));
        try driver.click_tag(ctx, "pages.previous");
        _ = try driver.settle(ctx, &screen);
        try equal(8, screen.page);
        screen.options.disabled = true;
        _ = try driver.settle(ctx, &screen);
        try driver.click_tag(ctx, "pages.previous");
        try driver.press_key(.home, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(8, screen.page);
        try equal(Id.none, ctx.focus);
        screen.options.disabled = false;
        screen.count = 0;
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(Id.none, ctx.focus);
        try equal(null, ctx.find_tag("pages.next"));
    }
}
