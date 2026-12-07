const std = @import("std");
const area = @import("kit/ScrollArea.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const Button = @import("kit/button.zig");
const layer = @import("layer.zig");
const metrics = @import("metrics.zig");
const event = @import("event.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const PIXELS: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);

const Screen = struct {
    disabled: bool = false,
    fits: bool = false,
    offset: metrics.Point = .{ .x = 0, .y = 0 },
    clip: ?metrics.Rect = null,
    button: enum { none, content, popup } = .none,
    fired: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const pixel = ctx.metrics.unit == .pixel;
        if (screen.button != .none) {
            _ = try element.box_begin(ctx, @src(), .{});
            _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = 12 } });
            ctx.close();
        }
        defer if (screen.button != .none) ctx.close();
        const result = try area.begin(ctx, @src(), .{
            .tag = "area",
            .horizontal_tag = "horizontal",
            .vertical_tag = "vertical",
            .disabled = screen.disabled,
            .width = .{ .fixed = if (pixel) 100 else 14 },
            .height = .{ .fixed = if (pixel) 80 else 8 },
            .content_size = if (screen.fits)
                .{ .width = 8, .height = 4 }
            else if (pixel)
                .{ .width = 200, .height = 180 }
            else
                .{ .width = 28, .height = 24 },
        });
        screen.offset = result.offset;
        screen.clip = result.clip;
        switch (screen.button) {
            .none => _ = try element.label(ctx, @src(), "Marker", .{ .tag = "marker" }),
            .content => try screen.draw_button(ctx),
            .popup => {
                _ = try layer.Overlay.new().placement(.below).card(.{}).begin(ctx, @src());
                try screen.draw_button(ctx);
                layer.Overlay.end(ctx);
            },
        }
        area.end(ctx);
    }

    fn draw_button(screen: *Screen, ctx: *context.Context) context.Error!void {
        const fired = try Button.draw(ctx, @src(), "Hidden", .{ .tag = "hidden" });
        screen.fired = screen.fired or fired;
    }
};

const Probe = struct {
    ctx: *context.Context,
    recorder: Testing,
    screen: Screen = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .ctx = try .create(gpa, .{}), .recorder = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.recorder.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.recorder.settle(probe.ctx, &probe.screen);
    }

    fn key(probe: *Probe, code: event.KeyCode) !void {
        try probe.recorder.press_key(code, .{});
        try probe.settle();
    }

    fn box(probe: *Probe, tag: []const u8) metrics.Rect {
        return probe.ctx.box_of(probe.ctx.find_tag(tag).?).?;
    }

    fn wheel(probe: *Probe, x: f32, y: f32, shift: bool) !void {
        try probe.recorder.push(.{ .wheel = .{
            .position = probe.box("area").center(),
            .delta = .{ .x = x, .y = y },
            .mods = .{ .shift = shift },
        } });
        try probe.settle();
    }

    fn mouse(probe: *Probe, position: metrics.Point, action: event.ButtonAction) !void {
        try probe.recorder.push(.{ .mouse = .{
            .position = position,
            .action = action,
            .button = .left,
        } });
        try probe.settle();
    }

    fn drag(probe: *Probe, start: metrics.Point, end: metrics.Point) !void {
        try probe.mouse(start, .press);
        try probe.recorder.push(.{ .motion = .{ .position = end } });
        try probe.settle();
        try probe.mouse(end, .release);
    }
};

test "ymui scroll_area: cell viewport and bars record; both wheel axes move content" {
    var probe: Probe = try .init(.cells(40, 30));
    defer probe.deinit();
    try probe.settle();
    try equal(metrics.Rect{ .width = 13, .height = 7 }, probe.screen.clip.?);
    try equal(metrics.Rect{ .x = 13, .width = 1, .height = 7 }, probe.box("vertical"));
    try equal(metrics.Rect{ .y = 7, .width = 13, .height = 1 }, probe.box("horizontal"));
    try expect(std.mem.find(u8, probe.recorder.recorded(), "0,0 13x7") != null);
    try probe.wheel(0, 2, true);
    try equal(2, probe.screen.offset.x);
    try equal(0, probe.screen.offset.y);
    try probe.wheel(3, 4, false);
    try equal(5, probe.screen.offset.x);
    try equal(4, probe.screen.offset.y);
    try equal(-5, probe.box("marker").x);
    try equal(-4, probe.box("marker").y);
}

test "ymui scroll_area: pixel bars drag on both axes and clamp outside the tracks" {
    var probe: Probe = try .init(PIXELS);
    defer probe.deinit();
    try probe.settle();
    try equal(metrics.Rect{ .width = 94, .height = 74 }, probe.screen.clip.?);
    try equal(metrics.Rect{ .x = 94, .width = 6, .height = 74 }, probe.box("vertical"));
    try equal(metrics.Rect{ .y = 74, .width = 94, .height = 6 }, probe.box("horizontal"));
    try expect(std.mem.find(u8, probe.recorder.recorded(), "color=muted radius=pill") != null);
    try probe.drag(.{ .x = 97, .y = 5 }, .{ .x = 97, .y = 160 });
    try equal(106, probe.screen.offset.y);
    try probe.drag(.{ .x = 5, .y = 77 }, .{ .x = 160, .y = 77 });
    try equal(106, probe.screen.offset.x);
    try probe.drag(.{ .x = 90, .y = 77 }, .{ .x = -10, .y = 77 });
    try equal(0, probe.screen.offset.x);
    try probe.drag(.{ .x = 97, .y = 68 }, .{ .x = 97, .y = -10 });
    try equal(0, probe.screen.offset.y);
}

test "ymui scroll_area: keys scroll only with focus; disabled and fitted content are inert" {
    var probe: Probe = try .init(.cells(40, 30));
    defer probe.deinit();
    try probe.settle();
    try probe.key(.page_down);
    try equal(0, probe.screen.offset.y);
    try probe.key(.tab);
    try probe.key(.right);
    try equal(1, probe.screen.offset.x);
    try probe.key(.left);
    try equal(0, probe.screen.offset.x);
    try probe.key(.down);
    try equal(1, probe.screen.offset.y);
    try probe.key(.up);
    try equal(0, probe.screen.offset.y);
    try probe.key(.page_down);
    try equal(7, probe.screen.offset.y);
    try probe.key(.page_up);
    try equal(0, probe.screen.offset.y);
    try probe.key(.end);
    try equal(17, probe.screen.offset.y);
    try probe.key(.home);
    try equal(0, probe.screen.offset.y);
    probe.screen.disabled = true;
    try probe.settle();
    try probe.wheel(2, 2, false);
    try probe.key(.end);
    try equal(0, probe.screen.offset.x);
    try equal(0, probe.screen.offset.y);
    probe.screen.fits = true;
    try probe.settle();
    try expect(probe.ctx.find_tag("vertical") == null);
    try expect(probe.ctx.find_tag("horizontal") == null);
}

test "ymui scroll_area: clipped built-in buttons must reject presses outside the viewport" {
    var probe: Probe = try .init(.cells(40, 30));
    defer probe.deinit();
    probe.screen.button = .content;
    try probe.settle();
    try probe.wheel(probe.box("hidden").width, 0, false);
    const button = probe.box("hidden");
    const clip = probe.screen.clip.?;
    try expect(button.x >= 0);
    try expect(button.x + button.width <= clip.x);
    try probe.mouse(button.center(), .press);
    try equal(.none, probe.ctx.capture);
    try probe.mouse(button.center(), .release);
    try expect(!probe.screen.fired);
}

test "ymui scroll_area: a partial button accepts a press and release only in the clip" {
    var probe: Probe = try .init(.cells(40, 30));
    defer probe.deinit();
    probe.screen.button = .content;
    try probe.settle();
    try probe.wheel(@floor(probe.box("hidden").width / 2), 0, false);
    const button = probe.box("hidden");
    const clip = probe.screen.clip.?;
    const hidden: metrics.Point = .{ .x = button.x, .y = button.y };
    const visible: metrics.Point = .{ .x = clip.x, .y = button.y };
    try expect(button.contains(hidden));
    try expect(!clip.contains(hidden));
    try expect(button.contains(visible));
    try expect(clip.contains(visible));
    try probe.mouse(hidden, .press);
    try equal(.none, probe.ctx.capture);
    try probe.mouse(hidden, .release);
    try expect(!probe.screen.fired);

    try probe.mouse(visible, .press);
    try equal(probe.ctx.find_tag("hidden").?, probe.ctx.capture);
    try probe.mouse(hidden, .release);
    try equal(.none, probe.ctx.capture);
    try expect(!probe.screen.fired);

    try probe.recorder.click(visible);
    try probe.settle();
    try expect(probe.screen.fired);
}

const Nested = struct {
    pub fn run(_: Nested, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = 30 },
            .height = .{ .fixed = 5 },
            .clip_x = true,
        });
        defer ctx.close();
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = 100 },
            .height = .{ .fixed = 14 },
            .clip_y = true,
        });
        defer ctx.close();
        _ = try Button.draw(ctx, @src(), "Nested", .{ .tag = "nested" });
    }
};

test "ymui scroll_area: nested clips intersect on their clipped axes" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, PIXELS);
    defer recorder.deinit();
    _ = try recorder.settle(ctx, Nested{});
    const target = ctx.target_of(ctx.find_tag("nested").?).?;
    try expect(target.box.width > 30);
    try expect(target.box.height > 14);
    try equal(metrics.Rect{ .width = 30, .height = 14 }, target.clip.?);
    try equal(.yes, ctx.match_point(.{ .x = 29, .y = 13 }, target));
    try equal(.clipped, ctx.match_point(.{ .x = 30, .y = 13 }, target));
    try equal(.clipped, ctx.match_point(.{ .x = 29, .y = 14 }, target));
}

test "ymui scroll_area: a popup anchored inside the viewport takes presses outside it" {
    var probe: Probe = try .init(.cells(40, 30));
    defer probe.deinit();
    probe.screen.button = .popup;
    try probe.settle();
    const point = probe.box("hidden").center();
    try expect(!probe.screen.clip.?.contains(point));
    try probe.mouse(point, .press);
    try equal(probe.ctx.find_tag("hidden").?, probe.ctx.capture);
    try probe.mouse(point, .release);
    try expect(probe.screen.fired);
}

test "ymui scroll_area: nested wheel chains to outer at top and bottom boundaries" {
    const Chained = struct {
        outer_y: f32 = 0,
        inner_y: f32 = 0,

        pub fn run(self: *@This(), ctx: *context.Context) context.Error!void {
            const outer = try area.begin(ctx, @src(), .{
                .tag = "outer_area",
                .width = .{ .fixed = 200 },
                .height = .{ .fixed = 160 },
                .content_size = .{ .width = 180, .height = 500 },
            });
            self.outer_y = outer.offset.y;
            _ = try element.box_begin(ctx, @src(), .{
                .width = .{ .fixed = 180 },
                .height = .{ .fixed = 40 },
            });
            ctx.close();
            const inner = try area.begin(ctx, @src(), .{
                .tag = "inner_area",
                .width = .{ .fixed = 180 },
                .height = .{ .fixed = 80 },
                .content_size = .{ .width = 160, .height = 200 },
            });
            self.inner_y = inner.offset.y;
            _ = try element.label(ctx, @src(), "Inner", .{ .tag = "inner_text" });
            area.end(ctx);
            area.end(ctx);
        }
    };
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, PIXELS);
    defer recorder.deinit();
    var screen: Chained = .{};
    _ = try recorder.settle(ctx, &screen);

    // Move outer into the middle using a point outside inner.
    const outer_box = ctx.box_of(ctx.find_tag("outer_area").?).?;
    const outer_only: metrics.Point = .{ .x = outer_box.x + 10, .y = outer_box.y + 10 };
    try recorder.push(.{ .wheel = .{ .position = outer_only, .delta = .{ .x = 0, .y = 2 } } });
    _ = try recorder.settle(ctx, &screen);
    try expect(screen.outer_y > 0);
    try equal(@as(f32, 0), screen.inner_y);

    // Inner is at top (0): wheel UP over inner must propagate to outer.
    const inner_center = ctx.box_of(ctx.find_tag("inner_area").?).?.center();
    const outer_before_up = screen.outer_y;
    try recorder.push(.{ .wheel = .{ .position = inner_center, .delta = .{ .x = 0, .y = -1 } } });
    _ = try recorder.settle(ctx, &screen);
    try equal(@as(f32, 0), screen.inner_y);
    try expect(screen.outer_y < outer_before_up);

    // Inner can scroll down: wheel DOWN over inner scrolls inner only, outer stays fixed.
    const outer_fixed = screen.outer_y;
    try recorder.push(.{ .wheel = .{ .position = inner_center, .delta = .{ .x = 0, .y = 2 } } });
    _ = try recorder.settle(ctx, &screen);
    try expect(screen.inner_y > 0);
    try equal(outer_fixed, screen.outer_y);

    // Scroll inner to its bottom limit; while scrolling inner, outer stays fixed.
    try recorder.push(.{ .wheel = .{ .position = inner_center, .delta = .{ .x = 0, .y = 20 } } });
    _ = try recorder.settle(ctx, &screen);
    const inner_bottom = screen.inner_y;
    try expect(inner_bottom > 0);
    try equal(outer_fixed, screen.outer_y);

    // Inner is now at bottom: wheel DOWN over inner must propagate to outer.
    try recorder.push(.{ .wheel = .{ .position = inner_center, .delta = .{ .x = 0, .y = 2 } } });
    _ = try recorder.settle(ctx, &screen);
    try equal(inner_bottom, screen.inner_y);
    try expect(screen.outer_y > outer_fixed);

    // Inner can scroll up from bottom: wheel UP scrolls inner only, outer stays fixed.
    const outer_after_down = screen.outer_y;
    const inner_now = ctx.box_of(ctx.find_tag("inner_area").?).?.center();
    try recorder.push(.{ .wheel = .{ .position = inner_now, .delta = .{ .x = 0, .y = -1 } } });
    _ = try recorder.settle(ctx, &screen);
    try expect(screen.inner_y < inner_bottom);
    try equal(outer_after_down, screen.outer_y);
}
