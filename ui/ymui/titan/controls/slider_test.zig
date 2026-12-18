//! The sliders through whole frames: the pointer, every key, the limits, the disabled look, the
//! focus ring after Tab only, and the geometry in cells and pixels.

const std = @import("std");
const metrics = @import("ymui").metrics;
const context = @import("ymui").context;
const component = @import("ymui").component;
const renderer = @import("ymui").renderer;
const slider_file = @import("slider.zig");
const Slider = slider_file;
const Id = @import("ymui").id.Id;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const KeyCode = @import("ymui").event.KeyCode;
const gpa = std.testing.allocator;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
const cells: Metrics = .cells(40, 5);
const tolerance = 0.0001;

const Probe = struct {
    ctx: *Context,
    t: Testing,

    fn init(frame_metrics: Metrics) !Probe {
        return .{ .ctx = try Context.create(gpa, .{}), .t = .init(gpa, frame_metrics) };
    }

    fn deinit(probe: *Probe) void {
        probe.t.deinit();
        probe.ctx.destroy(gpa);
    }

    fn frame(probe: *Probe, screen: anytype) !void {
        _ = try renderer.run_frame(probe.ctx, &probe.t, screen);
    }

    fn key(probe: *Probe, screen: anytype, code: KeyCode) !void {
        try probe.t.press_key(code, .{});
        try probe.frame(screen);
    }

    fn press(probe: *Probe, screen: anytype, x: f32) !void {
        const y = (try probe.box("s")).center().y;
        try probe.t.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = .{ .x = x, .y = y },
        } });
        try probe.frame(screen);
    }

    fn drag(probe: *Probe, screen: anytype, x: f32) !void {
        const y = (try probe.box("s")).center().y;
        try probe.t.push(.{ .motion = .{ .position = .{ .x = x, .y = y }, .button = .left } });
        try probe.frame(screen);
    }

    fn release(probe: *Probe, screen: anytype, x: f32) !void {
        const y = (try probe.box("s")).center().y;
        try probe.t.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = .{ .x = x, .y = y },
        } });
        try probe.frame(screen);
    }

    fn box(probe: *Probe, tag: []const u8) !metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.BoxNotFound;
    }

    fn has(probe: *Probe, line: []const u8) bool {
        return std.mem.find(u8, probe.t.recorded(), line) != null;
    }
};

const One = struct {
    value: *f32,
    changed: *bool,
    slider: Slider = .new(.none),

    pub fn run(screen: One, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{});
        screen.changed.* = try screen.slider.tag("s").value(screen.value).show(ctx, @src());
        component.column_end(ctx);
    }
};

test "ymui slider: the geometry in pixels" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: f32 = 0.5;
    var changed = false;
    const screen: One = .{ .value = &value, .changed = &changed };
    _ = try probe.t.settle(probe.ctx, screen);
    const box = try probe.box("s");
    try std.testing.expectEqual(160, box.width);
    try std.testing.expectEqual(20, box.height);
    try std.testing.expect(probe.has("rectangle 0,8 72x4 color=accent radius=pill\n"));
    try std.testing.expect(probe.has("rectangle 72,2 16x16 color=strong radius=pill\n"));
    try std.testing.expect(probe.has("rectangle 88,8 72x4 color=border radius=pill\n"));
}

test "ymui slider: the geometry in cells" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    var value: f32 = 0.5;
    var changed = false;
    const screen: One = .{ .value = &value, .changed = &changed };
    _ = try probe.t.settle(probe.ctx, screen);
    const box = try probe.box("s");
    try std.testing.expectEqual(16, box.width);
    try std.testing.expectEqual(1, box.height);
    const filled = "text 0,0 8x1 role=ui color=accent " ++
        "\"━━━━━━━━\"\n";
    try std.testing.expect(probe.has(filled));
    try std.testing.expect(probe.has("text 8,0 1x1 role=ui color=strong \"●\"\n"));
    const rest = "text 9,0 7x1 role=ui color=border " ++
        "\"───────\"\n";
    try std.testing.expect(probe.has(rest));
}

test "ymui slider: a press jumps, a drag moves and a release ends the drag" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: f32 = 0.5;
    var changed = false;
    const screen: One = .{ .value = &value, .changed = &changed };
    _ = try probe.t.settle(probe.ctx, screen);
    // The knob center follows the pointer: (x - 8) / (160 - 16).
    try probe.press(screen, 8 + 36);
    try std.testing.expectApproxEqAbs(0.25, value, tolerance);
    try std.testing.expect(changed);
    try probe.drag(screen, 8 + 108);
    try std.testing.expectApproxEqAbs(0.75, value, tolerance);
    // A drag past the end clamps.
    try probe.drag(screen, 400);
    try std.testing.expectApproxEqAbs(1, value, tolerance);
    try probe.drag(screen, -50);
    try std.testing.expectApproxEqAbs(0, value, tolerance);
    try probe.release(screen, -50);
    try std.testing.expectEqual(Id.none, probe.ctx.capture);
    try probe.drag(screen, 8 + 72);
    try std.testing.expectApproxEqAbs(0, value, tolerance);
    try std.testing.expect(!changed);
}

test "ymui slider: every key of a continuous slider" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: f32 = 0.5;
    var changed = false;
    const screen: One = .{ .value = &value, .changed = &changed };
    _ = try probe.t.settle(probe.ctx, screen);
    try probe.key(screen, .tab);
    // Step 0: a key moves 1/100 of the range.
    const cases = [_]struct { code: KeyCode, value: f32 }{
        .{ .code = .right, .value = 0.51 },
        .{ .code = .up, .value = 0.52 },
        .{ .code = .left, .value = 0.51 },
        .{ .code = .down, .value = 0.5 },
        .{ .code = .page_up, .value = 0.6 },
        .{ .code = .page_down, .value = 0.5 },
        .{ .code = .end, .value = 1 },
        .{ .code = .right, .value = 1 },
        .{ .code = .home, .value = 0 },
        .{ .code = .left, .value = 0 },
    };
    for (cases) |case| {
        try probe.key(screen, case.code);
        try std.testing.expectApproxEqAbs(case.value, value, tolerance);
    }
}

// no reference test: `git grep -il slider a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui slider: keys snap to the step and clamp" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: f32 = 0.3;
    var changed = false;
    const screen: One = .{
        .value = &value,
        .changed = &changed,
        .slider = Slider.new(.none).min(-1).max(1).step(0.25),
    };
    try probe.frame(screen);
    // A value off the step snaps to it.
    try std.testing.expectApproxEqAbs(0.25, value, tolerance);
    try std.testing.expect(changed);
    try probe.key(screen, .tab);
    try probe.key(screen, .right);
    try std.testing.expectApproxEqAbs(0.5, value, tolerance);
    try probe.key(screen, .page_up);
    try std.testing.expectApproxEqAbs(1, value, tolerance);
    try probe.key(screen, .page_down);
    try std.testing.expectApproxEqAbs(-1, value, tolerance);
    try probe.key(screen, .down);
    try std.testing.expectApproxEqAbs(-1, value, tolerance);
    try std.testing.expect(!changed);
    // A value past the end clamps.
    value = 7;
    try probe.frame(screen);
    try std.testing.expectApproxEqAbs(1, value, tolerance);
}

test "ymui slider: the focus ring shows after Tab only" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: f32 = 0.5;
    var changed = false;
    const screen: One = .{ .value = &value, .changed = &changed };
    _ = try probe.t.settle(probe.ctx, screen);
    try probe.press(screen, 80);
    try probe.release(screen, 80);
    try std.testing.expect(probe.ctx.focus != Id.none);
    try std.testing.expect(!probe.has("color=focus"));
    try probe.key(screen, .tab);
    try probe.key(screen, .tab);
    try std.testing.expect(probe.has("border 72,2 16x16 color=focus"));
}

// no reference test: `git grep -il slider a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui slider: a disabled slider takes no events and no tab stop" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: f32 = 0.5;
    var changed = false;
    const screen: One = .{
        .value = &value,
        .changed = &changed,
        .slider = Slider.new(.none).disabled(true),
    };
    _ = try probe.t.settle(probe.ctx, screen);
    try probe.press(screen, 20);
    try probe.release(screen, 20);
    try probe.key(screen, .tab);
    try probe.key(screen, .end);
    try std.testing.expectApproxEqAbs(0.5, value, tolerance);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
    try std.testing.expect(!changed);
    try std.testing.expect(probe.has("rectangle 0,8 72x4 color=raised"));
    try std.testing.expect(probe.has("color=faint radius=pill"));
}

const Whole = struct {
    value: *i32,
    slider: Slider,

    pub fn run(screen: Whole, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{});
        _ = try screen.slider.tag("s").value_int(screen.value).show(ctx, @src());
        component.column_end(ctx);
    }
};

// no reference test: `git grep -il slider a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui slider_int: steps, keys and the pointer" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: i32 = 4;
    const screen: Whole = .{ .value = &value, .slider = Slider.new(.none).max(10).step(2) };
    _ = try probe.t.settle(probe.ctx, screen);
    try probe.key(screen, .tab);
    try probe.key(screen, .right);
    try std.testing.expectEqual(6, value);
    try probe.key(screen, .down);
    try std.testing.expectEqual(4, value);
    try probe.key(screen, .page_up);
    try std.testing.expectEqual(10, value);
    try probe.key(screen, .home);
    try std.testing.expectEqual(0, value);
    try probe.key(screen, .end);
    try std.testing.expectEqual(10, value);
    // A press at 0.3 of the way snaps to the nearest step: 3 rounds to 4.
    try probe.press(screen, 8 + 144 * 0.3);
    try std.testing.expectEqual(4, value);
    try probe.release(screen, 8 + 144 * 0.3);
}

const Two = struct {
    low: *f32,
    high: *f32,
    slider: Slider = Slider.new(.none).step(0.25),

    pub fn run(screen: Two, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{});
        _ = try screen.slider.tag("s").values(screen.low, screen.high).show(ctx, @src());
        component.column_end(ctx);
    }
};

test "ymui range_slider: each thumb is a tab stop and the thumbs never cross" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var low: f32 = 0.25;
    var high: f32 = 0.75;
    const screen: Two = .{ .low = &low, .high = &high };
    _ = try probe.t.settle(probe.ctx, screen);
    try probe.key(screen, .tab);
    const low_id = probe.ctx.focus;
    try std.testing.expect(low_id != Id.none);
    try probe.key(screen, .end);
    try std.testing.expectApproxEqAbs(0.75, low, tolerance);
    try probe.key(screen, .home);
    try std.testing.expectApproxEqAbs(0, low, tolerance);
    try probe.key(screen, .right);
    try std.testing.expectApproxEqAbs(0.25, low, tolerance);
    try probe.key(screen, .tab);
    const high_id = probe.ctx.focus;
    try std.testing.expect(high_id != Id.none);
    try std.testing.expect(high_id != low_id);
    try probe.key(screen, .home);
    try std.testing.expectApproxEqAbs(0.25, high, tolerance);
    try probe.key(screen, .page_up);
    try std.testing.expectApproxEqAbs(1, high, tolerance);
    try probe.key(screen, .left);
    try std.testing.expectApproxEqAbs(0.75, high, tolerance);
    try probe.key(screen, .down);
    try std.testing.expectApproxEqAbs(0.5, high, tolerance);
    try probe.key(screen, .up);
    try std.testing.expectApproxEqAbs(0.75, high, tolerance);
    try probe.key(screen, .page_down);
    try std.testing.expectApproxEqAbs(0.25, high, tolerance);
    try std.testing.expectApproxEqAbs(0.25, low, tolerance);
    // The ring shows on the focused thumb only.
    try std.testing.expect(probe.has("color=focus"));
}

test "ymui range_slider: a press moves the nearer thumb and a drag stops at the other" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var low: f32 = 0.25;
    var high: f32 = 0.75;
    const screen: Two = .{ .low = &low, .high = &high };
    _ = try probe.t.settle(probe.ctx, screen);
    // The way of each thumb is 160 - 2 * 16 = 128; the high thumb starts 16 to the right.
    try probe.press(screen, 155);
    try std.testing.expectApproxEqAbs(1, high, tolerance);
    try std.testing.expectApproxEqAbs(0.25, low, tolerance);
    try probe.release(screen, 155);
    try probe.press(screen, 9);
    try std.testing.expectApproxEqAbs(0, low, tolerance);
    try probe.drag(screen, 400);
    try std.testing.expectApproxEqAbs(1, low, tolerance);
    try std.testing.expectApproxEqAbs(1, high, tolerance);
    try probe.release(screen, 400);
    try std.testing.expectEqual(Id.none, probe.ctx.capture);
    // A press gives the focus without the ring.
    try std.testing.expect(probe.ctx.focus != Id.none);
    try std.testing.expect(!probe.has("color=focus"));
}

// no reference test: `git grep -il slider a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui range_slider: a disabled range takes no events and no tab stop" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var low: f32 = 0.25;
    var high: f32 = 0.75;
    const screen: Two = .{
        .low = &low,
        .high = &high,
        .slider = Slider.new(.none).step(0.25).disabled(true),
    };
    _ = try probe.t.settle(probe.ctx, screen);
    try probe.press(screen, 9);
    try probe.release(screen, 9);
    try probe.key(screen, .tab);
    try probe.key(screen, .home);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
    try std.testing.expectApproxEqAbs(0.25, low, tolerance);
    try std.testing.expectApproxEqAbs(0.75, high, tolerance);
}

// no reference test: `git grep -il slider a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui wave8 slider: a vertical log slider follows height and multiplicative keys" {
    for ([_]Metrics{ .cells(40, 17), pixels }) |frame_metrics| {
        var probe: Probe = try .init(frame_metrics);
        defer probe.deinit();
        var value: f32 = 10;
        var changed = false;
        const height: f32 = if (frame_metrics.unit == .pixel) 160 else 15;
        const screen: One = .{
            .value = &value,
            .changed = &changed,
            .slider = Slider.new(.none).min(1).max(100).logarithmic().vertical()
                .height(.{ .fixed = height }),
        };
        _ = try probe.t.settle(probe.ctx, screen);
        const track = try probe.box("s");
        try std.testing.expectEqual(height, track.height);
        try std.testing.expectEqual(frame_metrics.line, track.width);
        try probe.t.click(track.center());
        try probe.frame(screen);
        try std.testing.expectApproxEqAbs(10, value, tolerance);
        try probe.key(screen, .page_up);
        const expected: f32 = @exp(@log(@as(f32, 100)) * 0.6);
        try std.testing.expectApproxEqAbs(expected, value, tolerance);
        try probe.t.click(.{ .x = track.center().x, .y = track.y });
        try probe.frame(screen);
        try std.testing.expectEqual(100, value);
        try probe.key(screen, .home);
        try std.testing.expectEqual(1, value);
    }
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Slider element builder.
test "ymui slider: value_int with no step moves by one" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var value: i32 = 4;
    const screen: Whole = .{ .value = &value, .slider = Slider.new(.none).max(10) };
    _ = try probe.t.settle(probe.ctx, screen);
    try probe.key(screen, .tab);
    try probe.key(screen, .right);
    try std.testing.expectEqual(5, value);
}
