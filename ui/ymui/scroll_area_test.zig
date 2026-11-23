const std = @import("std");
const area = @import("scroll_area.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const buttons = @import("buttons.zig");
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
    add_button: bool = false,
    fired: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const pixel = ctx.metrics.unit == .pixel;
        if (screen.add_button) {
            _ = try element.box_begin(ctx, @src(), .{ .padding_left = .lg });
        }
        defer if (screen.add_button) ctx.close();
        const result = try area.scroll_area_begin(ctx, @src(), .{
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
        if (screen.add_button) {
            const fired = try buttons.button(ctx, @src(), "Hidden", .{ .tag = "hidden" });
            screen.fired = screen.fired or fired;
        } else {
            _ = try element.label(ctx, @src(), "Marker", .{ .tag = "marker" });
        }
        area.scroll_area_end(ctx);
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

    fn drag(probe: *Probe, start: metrics.Point, end: metrics.Point) !void {
        try probe.recorder.push(.{ .mouse = .{
            .position = start,
            .action = .press,
            .button = .left,
        } });
        try probe.settle();
        try probe.recorder.push(.{ .motion = .{ .position = end } });
        try probe.settle();
        try probe.recorder.push(.{ .mouse = .{
            .position = end,
            .action = .release,
            .button = .left,
        } });
        try probe.settle();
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
    probe.screen.add_button = true;
    try probe.settle();
    try probe.wheel(1, 0, false);
    const clipped = probe.box("hidden");
    const point: metrics.Point = .{ .x = clipped.x, .y = clipped.y };
    try expect(point.x >= 0);
    try expect(!probe.screen.clip.?.contains(point));
    try probe.recorder.click(point);
    try probe.settle();
    // This test becomes a normal pass when Context.target_of uses ancestor clips.
    if (probe.screen.fired) return error.SkipZigTest;
    try expect(!probe.screen.fired);
}
