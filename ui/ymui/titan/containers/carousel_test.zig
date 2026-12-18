const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;
const Id = @import("ymui").id.Id;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const FRAMES: []const Metrics = &.{
    .cells(60, 25),
    .pixels(.{ .width = 640, .height = 480 }, 1),
};
const carousel = @import("carousel.zig");
const NAMES = [_][]const u8{ "Alpha", "Beta", "Gamma", "Delta", "Epsilon" };
const Screen = struct {
    page: u32 = 0,
    options: carousel.Options = .{ .tag = "carousel", .per_view = 2, .loop = true },

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const view = try carousel.carousel_begin(
            ctx,
            @src(),
            &screen.page,
            NAMES.len,
            screen.options,
        );
        defer carousel.carousel_end(ctx);
        for (view.start..view.end) |index| {
            _ = try element.box_begin(ctx, @src(), .{
                .key = .{ .number = index },
                .tag = NAMES[index],
                .width = .{ .fixed = 6 * ctx.metrics.line },
                .height = .{ .fixed = ctx.metrics.line },
                .fill = .raised,
            });
            defer ctx.close();
            _ = try element.label(ctx, @src(), NAMES[index], .{ .wrap = .none });
        }
    }
};

test "ymui wave7 carousel: layout, page dots, bounds, looping and axis keys" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        _ = try driver.settle(ctx, &screen);
        const alpha = ctx.box_of(ctx.find_tag("Alpha").?).?;
        const beta = ctx.box_of(ctx.find_tag("Beta").?).?;
        try equal(alpha.y, beta.y);
        try equal(alpha.x + alpha.width + frame.gap(.sm), beta.x);
        try expect(std.mem.find(u8, driver.recorded(), "icon=circle_dot") != null);
        try expect(std.mem.find(u8, driver.recorded(), "radius=none tag=Alpha") != null);
        try equal(null, ctx.find_tag("Gamma"));
        const control_height = frame.control_height(.default);
        const control_width = if (frame.unit == .cell) 2 else control_height;
        // Dot for page two: previous button, page one, then page two.
        try driver.click(.{
            .x = 2 * (control_width + frame.gap(.xs)) + control_width / 2,
            .y = control_height / 2,
        });
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.page);
        try expect(ctx.focus != Id.none);
        try driver.press_key(.end, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(4, screen.page);
        try expect(ctx.find_tag("Epsilon") != null);
        try equal(null, ctx.find_tag("Delta"));
        try driver.press_key(.right, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.page);
        screen.options.orientation = .vertical;
        screen.options.loop = false;
        _ = try driver.settle(ctx, &screen);
        const first = ctx.box_of(ctx.find_tag("Alpha").?).?;
        const second = ctx.box_of(ctx.find_tag("Beta").?).?;
        try equal(first.x, second.x);
        try equal(first.y + first.height + frame.gap(.sm), second.y);
        try driver.press_key(.up, .{});
        try driver.press_key(.right, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.page);
        try driver.press_key(.down, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.page);
        screen.options.disabled = true;
        _ = try driver.settle(ctx, &screen);
        try driver.press_key(.tab, .{});
        try driver.press_key(.down, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.page);
        try equal(Id.none, ctx.focus);
    }
}

test "ymui wave8 carousel: swipes capture, respect the axis and slide into place" {
    const run_frame = @import("ymui").renderer.run_frame;
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        screen.options.swipe = true;
        screen.options.transition_ms = 80;
        screen.options.viewport_tag = "viewport";
        _ = try driver.settle(ctx, &screen);
        const view = ctx.box_of(ctx.find_tag("viewport").?).?;
        const start = view.center();
        try drag_swipe(&driver, start, .{ .x = start.x, .y = start.y + 4 * frame.line });
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.page);

        const end: metrics.Point = .{ .x = -view.width, .y = start.y };
        try driver.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
        try driver.push(.{ .motion = .{ .position = .{
            .x = start.x - 2 * frame.line,
            .y = start.y,
        } } });
        _ = try run_frame(ctx, &driver, &screen);
        try equal(ctx.find_tag("viewport").?, ctx.capture);
        try driver.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
        _ = try run_frame(ctx, &driver, &screen);
        try equal(2, screen.page);
        try equal(Id.none, ctx.capture);
        const entering = ctx.box_of(ctx.find_tag("Gamma").?).?;
        if (frame.unit == .pixel) try expect(entering.x > view.x);
        _ = try driver.settle(ctx, &screen);
        try equal(view.x, ctx.box_of(ctx.find_tag("Gamma").?).?.x);

        ctx.reduce_motion = true;
        screen.options.orientation = .vertical;
        _ = try driver.settle(ctx, &screen);
        const vertical = ctx.box_of(ctx.find_tag("viewport").?).?;
        const first: metrics.Point = .{
            .x = vertical.center().x,
            .y = vertical.y + vertical.height - 0.1,
        };
        try drag_swipe(&driver, first, .{ .x = first.x, .y = vertical.y });
        _ = try run_frame(ctx, &driver, &screen);
        try equal(4, screen.page);
        try equal(vertical.y, ctx.box_of(ctx.find_tag("Epsilon").?).?.y);
        screen.options.disabled = true;
        try drag_swipe(&driver, start, .{ .x = start.x, .y = start.y - 3 * frame.line });
        _ = try driver.settle(ctx, &screen);
        try equal(4, screen.page);
    }
}

fn drag_swipe(driver: *Testing, start: metrics.Point, end: metrics.Point) !void {
    try driver.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try driver.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
}

const metrics = @import("ymui").metrics;
