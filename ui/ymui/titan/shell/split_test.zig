const std = @import("std");
const split = @import("split.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const event = @import("ymui").event;
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const PIXELS: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);

const Screen = struct {
    ratio: f32 = 0.5,
    options: split.Options = .{
        .tag = "split",
        .divider_tag = "divider",
        .first_tag = "first",
        .second_tag = "second",
    },
    changes: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const panes = try split.split_begin(ctx, @src(), &screen.ratio, screen.options);
        if (panes.changed) screen.changes += 1;
        _ = try element.label(ctx, @src(), "First", .{});
        try split.split_next(ctx, panes);
        _ = try element.label(ctx, @src(), "Second", .{});
        split.split_end(ctx);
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

    fn mouse(probe: *Probe, point: metrics.Point, kind: event.ButtonAction, count: u8) !void {
        try probe.recorder.push(.{ .mouse = .{
            .position = point,
            .action = kind,
            .button = .left,
            .clicks = count,
        } });
        try probe.settle();
    }

    fn drag_to(probe: *Probe, end: metrics.Point) !void {
        try probe.mouse(probe.box("divider").center(), .press, 1);
        try probe.recorder.push(.{ .motion = .{ .position = end } });
        try probe.settle();
        try probe.mouse(end, .release, 1);
    }
};

test "ymui split: horizontal cells record both panes and each keyboard resize path" {
    var probe: Probe = try .init(.cells(31, 10));
    defer probe.deinit();
    probe.screen.options.first_min = 4;
    probe.screen.options.second_min = 6;
    try probe.settle();
    try equal(metrics.Rect{ .x = 15, .width = 1, .height = 10 }, probe.box("divider"));
    try equal(16, probe.box("second").x);
    try expect(std.mem.find(u8, probe.recorder.recorded(), "color=splitter") != null);
    try probe.key(.left);
    try equal(15, probe.box("first").width);
    try probe.key(.tab);
    try equal(probe.ctx.find_tag("divider").?, probe.ctx.focus);
    try probe.key(.right);
    try equal(16, probe.box("first").width);
    try probe.key(.left);
    try equal(15, probe.box("first").width);
    try probe.key(.down);
    try equal(15, probe.box("first").width);
    try probe.key(.home);
    try equal(4, probe.box("first").width);
    try probe.key(.end);
    try equal(6, probe.box("second").width);
    try probe.key(.enter);
    try equal(0.5, probe.screen.ratio);
    try equal(5, probe.screen.changes);
}

test "ymui split: vertical pixel panes record; drag clamps to each minimum and resets" {
    var probe: Probe = try .init(PIXELS);
    defer probe.deinit();
    probe.screen.options.orientation = .vertical;
    probe.screen.options.height = .{ .fixed = 124 };
    probe.screen.options.first_min = 28;
    probe.screen.options.second_min = 36;
    probe.screen.options.reset_ratio = 0.4;
    try probe.settle();
    try equal(metrics.Rect{ .y = 58, .width = 320, .height = 8 }, probe.box("divider"));
    try equal(66, probe.box("second").y);
    try expect(std.mem.find(u8, probe.recorder.recorded(), "320x1") != null);
    try probe.drag_to(.{ .x = 160, .y = -100 });
    try equal(28, probe.box("first").height);
    try probe.drag_to(.{ .x = 160, .y = 200 });
    try equal(36, probe.box("second").height);
    const divider = probe.box("divider").center();
    try probe.mouse(divider, .press, 2);
    try equal(@as(f32, 0.4), probe.screen.ratio);
    try probe.mouse(divider, .release, 2);
    try equal(@as(f32, 46.4), probe.box("first").height);
    try probe.key(.tab);
    try probe.key(.up);
    try equal(@as(f32, 38.4), probe.box("first").height);
    try probe.key(.down);
    try equal(@as(f32, 46.4), probe.box("first").height);
    try probe.key(.right);
    try equal(@as(f32, 46.4), probe.box("first").height);
}

test "ymui split: hovering or dragging divider sets resize pointer cursor" {
    var probe: Probe = try .init(PIXELS);
    defer probe.deinit();
    probe.screen.options.orientation = .horizontal;
    try probe.settle();
    try equal(@as(f32, 8), probe.box("divider").width);
    try probe.recorder.move_to(probe.ctx, "divider");
    try probe.settle();
    try equal(.resize_horizontal, probe.ctx.extras.pointer);

    probe.screen.options.orientation = .vertical;
    try probe.settle();
    try equal(@as(f32, 8), probe.box("divider").height);
    try probe.recorder.move_to(probe.ctx, "divider");
    try probe.settle();
    try equal(.resize_vertical, probe.ctx.extras.pointer);
}

test "ymui split: disabled input and unsatisfiable minima leave the preferred ratio alone" {
    var probe: Probe = try .init(.cells(31, 10));
    defer probe.deinit();
    probe.screen.options.disabled = true;
    try probe.settle();
    try probe.key(.tab);
    try probe.key(.end);
    try probe.drag_to(.{ .x = 24, .y = 5 });
    try equal(.none, probe.ctx.focus);
    try equal(0.5, probe.screen.ratio);
    try equal(0, probe.screen.changes);
    probe.screen.options.disabled = false;
    probe.screen.options.first_min = 30;
    probe.screen.options.second_min = 20;
    try probe.settle();
    try equal(18, probe.box("first").width);
    try equal(12, probe.box("second").width);
    try equal(0.5, probe.screen.ratio);
}
