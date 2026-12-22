//! Exercise known-size placement, dismissals and timers through the frame builder.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const popover = @import("popover.zig");
const renderer = @import("ymui").renderer;
const Testing = @import("ymui").testing.Testing;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const gpa = std.testing.allocator;
const cells: metrics.Metrics = .cells(40, 16);
const pixels: metrics.Metrics = .pixels(.{ .width = 400, .height = 240 }, 1);

const Screen = struct {
    open: bool = false,
    hover: bool = false,
    alignment: element.Align = .start,
    side: popover.Side = .below,
    result: popover.Result = .{},
    closed: ?popover.CloseCause = null,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const pixel = ctx.metrics.unit == .pixel;
        _ = try element.box_begin(ctx, @src(), .{
            .direction = .column,
            .width = .grow,
            .height = .grow,
            .align_x = screen.alignment,
            .align_y = screen.alignment,
        });
        defer element.box_end(ctx);
        const anchor = try element.box_begin(ctx, @src(), .{
            .tag = "anchor",
            .width = .{ .fixed = if (pixel) 60 else 8 },
            .height = .{ .fixed = ctx.metrics.line },
        });
        element.box_end(ctx);
        const card = popover.Popover.new()
            .tag("card")
            .side(screen.side)
            .width(if (pixel) 140 else 18)
            .height(if (pixel) 80 else 5);
        const delays: popover.Popover.HoverDelays = .{ .open_ms = 100, .close_ms = 50 };
        const chosen = if (screen.hover) card.hover_card(delays) else card;
        screen.result = try chosen.begin(ctx, @src(), anchor, &screen.open);
        if (screen.result.closed) |cause| screen.closed = cause;
        if (screen.result.card != null) {
            defer screen.result.end(ctx);
            _ = try element.label(ctx, @src(), "Card body", .{});
        }
    }
};

fn box(ctx: *context.Context, tag: []const u8) !metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag) orelse return error.TagNotFound) orelse error.NoBox;
}

fn geometry(frame: metrics.Metrics, side: popover.Side, width: f32, height: f32) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ui: Testing = .init(gpa, frame);
    defer ui.deinit();
    var screen: Screen = .{ .open = true, .alignment = .end, .side = side };
    _ = try ui.settle(ctx, &screen);
    const anchor = try box(ctx, "anchor");
    const card = try box(ctx, "card");
    try equal(width, card.width);
    try equal(height, card.height);
    switch (side) {
        .below => {
            try equal(anchor.y, card.y + card.height);
            try equal(frame.size.width, card.x + card.width);
        },
        .right => {
            try equal(anchor.x, card.x + card.width);
            try equal(frame.size.height, card.y + card.height);
        },
        else => unreachable,
    }
    try expect(std.mem.find(u8, ui.recorded(), "color=raised radius=card tag=card") != null);
    try expect(std.mem.find(u8, ui.recorded(), "\"Card body\"") != null);
}

test "ymui popover: flip below to above and keep the width in cells" {
    try geometry(cells, .below, 18, 5);
}

test "ymui popover: flip right to left and keep the height in pixels" {
    try geometry(pixels, .right, 140, 80);
}

test "ymui popover: Escape and outside press close, but closed popover takes no events" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ui: Testing = .init(gpa, cells);
    defer ui.deinit();
    var screen: Screen = .{};
    _ = try ui.settle(ctx, &screen);
    try ui.press_key(.escape, .{});
    try ui.click(.{ .x = 39, .y = 15 });
    _ = try renderer.run_frame(ctx, &ui, &screen);
    try equal(null, screen.result.card);
    try equal(null, screen.closed);
    const unused = ctx.frame_events();
    try equal(3, unused.len);
    for (unused[0..3]) |input| try expect(!input.handled);
    screen.open = true;
    _ = try ui.settle(ctx, &screen);
    try ui.press_key(.escape, .{});
    _ = try ui.settle(ctx, &screen);
    try equal(popover.CloseCause.escape, screen.closed.?);
    try equal(ctx.find_tag("anchor").?, ctx.focus);
    screen.open = true;
    _ = try ui.settle(ctx, &screen);
    try ui.click_tag(ctx, "card");
    _ = try ui.settle(ctx, &screen);
    try expect(screen.open);
    try ui.click(.{ .x = 39, .y = 15 });
    _ = try ui.settle(ctx, &screen);
    try equal(popover.CloseCause.outside_press, screen.closed.?);
    try expect(!screen.open);
}

test "ymui popover: hover delays open and close and cancels close over the card" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ui: Testing = .init(gpa, cells);
    defer ui.deinit();
    ui.frame_ms = 0;
    var screen: Screen = .{ .hover = true };
    _ = try ui.settle(ctx, &screen);
    try ui.move_to(ctx, "anchor");
    const waiting = try renderer.run_frame(ctx, &ui, &screen);
    try equal(100, waiting.wake_at_ms.?);
    ui.clock_ms = 99;
    _ = try renderer.run_frame(ctx, &ui, &screen);
    try expect(!screen.open);
    ui.clock_ms = 100;
    _ = try ui.settle(ctx, &screen);
    try expect(screen.open);
    try ui.push(.{ .motion = .{ .position = .{ .x = 39, .y = 15 } } });
    const leaving = try renderer.run_frame(ctx, &ui, &screen);
    try equal(150, leaving.wake_at_ms.?);
    ui.clock_ms = 149;
    try ui.move_to(ctx, "card");
    const staying = try renderer.run_frame(ctx, &ui, &screen);
    try equal(null, staying.wake_at_ms);
    try expect(screen.open);
    try ui.push(.{ .motion = .{ .position = .{ .x = 39, .y = 15 } } });
    _ = try renderer.run_frame(ctx, &ui, &screen);
    ui.clock_ms = 199;
    _ = try renderer.run_frame(ctx, &ui, &screen);
    try equal(popover.CloseCause.hover_left, screen.closed.?);
    try expect(!screen.open);
}

test "ymui popover: scrollable option draws vbar, scrolls, and chains" {
    const ScrollScreen = struct {
        open: bool = true,
        outer_wheel_hits: u32 = 0,

        pub fn run(s: *@This(), ctx: *context.Context) context.Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
            defer element.box_end(ctx);
            const anchor = try element.box_begin(ctx, @src(), .{
                .tag = "anchor",
                .width = .{ .fixed = 60 },
                .height = .{ .fixed = 20 },
            });
            element.box_end(ctx);
            const pop = popover.Popover.new()
                .tag("scroll_pop")
                .width(180)
                .height(80)
                .scrollable(true);
            const res = try pop.begin(ctx, @src(), anchor, &s.open);
            if (res.card != null) {
                defer res.end(ctx);
                for (0..15) |i| {
                    var buf: [24]u8 = undefined;
                    const lbl = std.fmt.bufPrint(&buf, "Item {d}", .{i}) catch unreachable;
                    _ = try element.label(ctx, @src(), lbl, .{ .key = .{ .number = i } });
                }
            }
            for (ctx.frame_events()) |ev| {
                if (!ev.handled and ev.data == .wheel) s.outer_wheel_hits += 1;
            }
        }
    };

    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const frame_px: metrics.Metrics = .pixels(.{ .width = 400, .height = 300 }, 1);
    var ui: Testing = .init(gpa, frame_px);
    defer ui.deinit();
    var screen: ScrollScreen = .{};
    _ = try ui.settle(ctx, &screen);

    const card = ctx.box_of(ctx.find_tag("scroll_pop").?).?;
    try expect(ctx.find_tag("popover_vbar") != null);

    // At top boundary, wheel up chains out (unhandled).
    try ui.push(.{ .wheel = .{ .position = card.center(), .delta = .{ .x = 0, .y = -3 } } });
    _ = try ui.settle(ctx, &screen);
    try equal(@as(u32, 1), screen.outer_wheel_hits);

    // Wheel down scrolls inside popover and consumes the event.
    try ui.push(.{ .wheel = .{ .position = card.center(), .delta = .{ .x = 0, .y = 3 } } });
    _ = try ui.settle(ctx, &screen);
    try equal(@as(u32, 1), screen.outer_wheel_hits);
}

test "ymui popover: a press on the card padding keeps the focus on the stop that had it" {
    const Stops = struct {
        open: bool = true,

        pub fn run(s: *@This(), ctx: *context.Context) context.Error!void {
            const anchor = try element.box_begin(ctx, @src(), .{
                .tag = "anchor",
                .width = .{ .fixed = 60 },
                .height = .{ .fixed = ctx.metrics.line },
            });
            element.box_end(ctx);
            var result = try popover.Popover.new().tag("card").width(140).height(100)
                .begin(ctx, @src(), anchor, &s.open);
            if (result.card == null) return;
            defer result.end(ctx);
            for ([_][]const u8{ "first", "second" }, 0..) |tag, index| {
                const id = try element.box_begin(ctx, @src(), .{
                    .key = .{ .number = index },
                    .tag = tag,
                    .width = .{ .fixed = 20 },
                    .height = .{ .fixed = 20 },
                });
                element.box_end(ctx);
                _ = try ctx.tab_stop(id, .stop, 0);
            }
        }
    };
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ui: Testing = .init(gpa, pixels);
    defer ui.deinit();
    var screen: Stops = .{};
    _ = try ui.settle(ctx, &screen);
    try equal(ctx.find_tag("first").?, ctx.focus);
    try ui.press_key(.tab, .{});
    _ = try ui.settle(ctx, &screen);
    try equal(ctx.find_tag("second").?, ctx.focus);
    const card = try box(ctx, "card");
    try ui.click(.{ .x = card.x + card.width - 10, .y = card.y + card.height - 10 });
    _ = try ui.settle(ctx, &screen);
    try expect(screen.open);
    try equal(ctx.find_tag("second").?, ctx.focus);
}
