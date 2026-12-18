//! Spinners and progress bars through whole frames: the turn and the moving band over time,
//! reduce motion, the clamp of the value, no events, and the geometry in cells and pixels.

const std = @import("std");
const metrics = @import("ymui").metrics;
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const renderer = @import("ymui").renderer;
const Id = @import("ymui").id.Id;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const Rect = metrics.Rect;
const gpa = std.testing.allocator;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
const cells: Metrics = .cells(40, 10);

/// A context and the testing renderer, running `Screen`.
fn Probe(comptime Screen: type) type {
    return struct {
        const P = @This();

        ctx: *Context,
        t: Testing,

        fn init(frame_metrics: Metrics, options: context.Options) !P {
            return .{ .ctx = try Context.create(gpa, options), .t = .init(gpa, frame_metrics) };
        }

        fn deinit(probe: *P) void {
            probe.t.deinit();
            probe.ctx.destroy(gpa);
        }

        fn settle(probe: *P, screen: Screen) !u32 {
            return probe.t.settle(probe.ctx, screen);
        }

        /// One frame at `clock_ms`.
        fn frame_at(probe: *P, clock_ms: u64, screen: Screen) !command.Frame {
            probe.t.clock_ms = clock_ms;
            return renderer.run_frame(probe.ctx, &probe.t, screen);
        }

        fn id_of(probe: *const P, tag: []const u8) !Id {
            return probe.ctx.find_tag(tag) orelse error.TagNotFound;
        }

        fn box_of(probe: *const P, tag: []const u8) !Rect {
            return probe.ctx.box_of(try probe.id_of(tag)) orelse error.TagNotFound;
        }

        fn recorded_has(probe: *P, part: []const u8) bool {
            return std.mem.find(u8, probe.t.recorded(), part) != null;
        }

        /// A focus ring: a border in the focus color or of the focus kind.
        fn ring_shown(probe: *P) bool {
            return probe.recorded_has("color=focus kind=") or probe.recorded_has("kind=focus");
        }

        /// The box of the first text command that shows `label`.
        fn shown(probe: *P, label: []const u8) ?Rect {
            std.debug.assert(label.len <= label_bytes_max);
            var buffer: [label_bytes_max + 2]u8 = undefined;
            const quoted = std.mem.print(&buffer, "\"{s}\"", .{label}) catch unreachable;
            return record_box(probe.t.recorded(), "text ", quoted);
        }

        /// The box of the first rectangle in the color `token`.
        fn rect_in(probe: *P, token: command.ColorToken) ?Rect {
            var buffer: [label_bytes_max]u8 = undefined;
            const part = std.mem.print(&buffer, "color={t} ", .{token}) catch unreachable;
            return record_box(probe.t.recorded(), "rectangle ", part);
        }
    };
}

const label_bytes_max = 32;
const record_lines_max = 4096;

/// The box on the first record line that starts with `head` and holds `part`.
fn record_box(recorded: []const u8, head: []const u8, part: []const u8) ?Rect {
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    for (0..record_lines_max) |_| {
        const line = lines.next() orelse return null;
        if (!std.mem.startsWith(u8, line, head)) continue;
        if (std.mem.find(u8, line, part) == null) continue;
        var words = std.mem.tokenizeAny(u8, line[head.len..], " ,x");
        var values: [4]f32 = undefined;
        for (&values) |*value| {
            const word = words.next() orelse return null;
            value.* = std.fmt.parseFloat(f32, word) catch return null;
        }
        return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
    }
    std.debug.panic("the record has more than {d} lines", .{record_lines_max});
}

const progress = @import("progress.zig");
const Spinner = @import("spinner.zig");
const Tone = @import("badges.zig").Tone;

const Bar = struct {
    value: ?f32,
    width: f32,
    tone: Tone = .accent,
    disabled: bool = false,

    pub fn run(screen: Bar, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .direction = .column,
            .width = .{ .fixed = screen.width },
            .padding = .sm,
        });
        try progress.progress_bar(ctx, @src(), screen.value, .{
            .tag = "bar",
            .tone = screen.tone,
            .disabled = screen.disabled,
        });
        element.box_end(ctx);
    }
};

test "ymui progress: the part clamps to 0..1 and NaN is 0" {
    try std.testing.expectEqual(0, progress.clamp_part(-0.5));
    try std.testing.expectEqual(0, progress.clamp_part(std.math.nan(f32)));
    try std.testing.expectEqual(0.4, progress.clamp_part(0.4));
    try std.testing.expectEqual(1, progress.clamp_part(1.5));
}

test "ymui progress: a determinate bar in pixels fills its part in the tone" {
    var probe: Probe(Bar) = try .init(pixels, .{});
    defer probe.deinit();
    _ = try probe.settle(.{ .value = 0.4, .width = 208 });
    const track = try probe.box_of("bar");
    try std.testing.expectEqual(Rect{ .x = 4, .y = 4, .width = 200, .height = 4 }, track);
    const fill = probe.rect_in(.accent).?;
    try std.testing.expectEqual(track.x, fill.x);
    try std.testing.expectApproxEqAbs(80, fill.width, 0.01);
    try std.testing.expectEqual(track.height, fill.height);
    try std.testing.expect(probe.recorded_has("color=border radius=pill tag=bar"));
}

test "ymui progress: a determinate bar in cells" {
    var probe: Probe(Bar) = try .init(cells, .{});
    defer probe.deinit();
    _ = try probe.settle(.{ .value = 0.4, .width = 22 });
    const track = try probe.box_of("bar");
    try std.testing.expectEqual(Rect{ .x = 1, .y = 1, .width = 20, .height = 1 }, track);
    const fill = probe.rect_in(.accent).?;
    try std.testing.expectApproxEqAbs(8, fill.width, 0.01);
    try std.testing.expectEqual(1, fill.height);
}

test "ymui progress: out of range values clamp, and tone and disabled color the fill" {
    var probe: Probe(Bar) = try .init(pixels, .{});
    defer probe.deinit();
    _ = try probe.settle(.{ .value = 1.5, .width = 208 });
    try std.testing.expectApproxEqAbs(200, probe.rect_in(.accent).?.width, 0.01);
    for ([_]f32{ -0.5, 0, std.math.nan(f32) }) |value| {
        _ = try probe.settle(.{ .value = value, .width = 208 });
        try std.testing.expect(probe.rect_in(.accent) == null);
    }
    _ = try probe.settle(.{ .value = 0.5, .width = 208, .tone = .danger });
    try std.testing.expectApproxEqAbs(100, probe.rect_in(.danger).?.width, 0.01);
    _ = try probe.settle(.{ .value = 0.5, .width = 208, .disabled = true });
    try std.testing.expect(probe.rect_in(.faint) != null);
    try std.testing.expect(probe.rect_in(.accent) == null);
}

test "ymui progress: an indeterminate band moves with time and asks for its next step" {
    var probe: Probe(Bar) = try .init(pixels, .{});
    defer probe.deinit();
    const screen: Bar = .{ .value = null, .width = 208 };
    _ = try probe.frame_at(0, screen);
    const start = try probe.frame_at(0, screen);
    try std.testing.expect(start.wake_at_ms != null);
    const track = try probe.box_of("bar");
    const first = probe.rect_in(.accent).?;
    try std.testing.expectEqual(track.x, first.x);
    try std.testing.expectApproxEqAbs(60, first.width, 0.01);
    const later = try probe.frame_at(400, screen);
    try std.testing.expect(later.wake_at_ms.? > 400);
    try std.testing.expect(probe.rect_in(.accent).?.x > first.x);
    // Half a period (sampled in 33 ms steps): the band is near the end of the track.
    _ = try probe.frame_at(800, screen);
    const end = probe.rect_in(.accent).?;
    try std.testing.expectApproxEqAbs(track.x + track.width, end.x + end.width, 2);
}

test "ymui progress: reduce motion keeps the band still at the center" {
    var probe: Probe(Bar) = try .init(pixels, .{ .reduce_motion = true });
    defer probe.deinit();
    const screen: Bar = .{ .value = null, .width = 208 };
    for ([_]u64{ 0, 400, 800 }) |clock_ms| {
        const frame = try probe.frame_at(clock_ms, screen);
        try std.testing.expectEqual(null, frame.wake_at_ms);
        try std.testing.expectApproxEqAbs(4 + 70, probe.rect_in(.accent).?.x, 0.01);
    }
}

const Spinners = struct {
    size: metrics.ControlSize = .default,
    icon: command.Icon = .loader_circle,
    period_ms: u32 = Spinner.PERIOD_MS,

    pub fn run(screen: Spinners, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .padding = .sm });
        try Spinner.draw(ctx, @src(), .{
            .tag = "spinner",
            .size = screen.size,
            .icon = screen.icon,
            .period_ms = screen.period_ms,
        });
        element.box_end(ctx);
    }
};

test "ymui progress: the spinner turns a quarter at a time and asks for its next step" {
    var probe: Probe(Spinners) = try .init(cells, .{});
    defer probe.deinit();
    const glyphs = Spinner.GLYPHS;
    const times = [_]u64{ 125, 375, 625, 875, 1125 };
    for (times, [_]usize{ 0, 1, 2, 3, 0 }) |clock_ms, index| {
        const frame = try probe.frame_at(clock_ms, .{});
        try std.testing.expect(probe.shown(glyphs[index]) != null);
        try std.testing.expect(frame.wake_at_ms.? > clock_ms);
    }
    try std.testing.expect(probe.recorded_has("icon=loader_circle"));
}

test "ymui progress: reduce motion keeps the spinner still" {
    var probe: Probe(Spinners) = try .init(cells, .{ .reduce_motion = true });
    defer probe.deinit();
    for ([_]u64{ 0, 260, 510 }) |clock_ms| {
        const frame = try probe.frame_at(clock_ms, .{});
        try std.testing.expect(probe.shown(Spinner.GLYPHS[0]) != null);
        try std.testing.expectEqual(null, frame.wake_at_ms);
    }
}

test "ymui progress: the spinner is a square of the control height in pixels, a cell in cells" {
    const sides = [_]f32{ 18, 22, 28, 32 };
    for (std.enums.values(metrics.ControlSize), sides) |size, side| {
        var probe: Probe(Spinners) = try .init(pixels, .{});
        defer probe.deinit();
        _ = try probe.frame_at(0, .{ .size = size });
        _ = try probe.frame_at(0, .{ .size = size });
        const box = try probe.box_of("spinner");
        try std.testing.expectEqual(Rect{ .x = 4, .y = 4, .width = side, .height = side }, box);
        try std.testing.expectEqual(box.center(), probe.shown(Spinner.GLYPHS[0]).?.center());
    }
    var probe: Probe(Spinners) = try .init(cells, .{});
    defer probe.deinit();
    _ = try probe.frame_at(0, .{});
    _ = try probe.frame_at(0, .{});
    const box = try probe.box_of("spinner");
    try std.testing.expectEqual(Rect{ .x = 1, .y = 1, .width = 1, .height = 1 }, box);
}

test "ymui progress: no click, no focus and no tab stop" {
    var probe: Probe(Bar) = try .init(cells, .{});
    defer probe.deinit();
    const screen: Bar = .{ .value = 0.4, .width = 22 };
    _ = try probe.settle(screen);
    try probe.t.click_tag(probe.ctx, "bar");
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
    try std.testing.expect(!probe.ring_shown());
}

test "ymui wave8 spinner: a custom icon turns at the chosen period in pixels only" {
    const screen: Spinners = .{ .icon = .refresh, .period_ms = 800 };
    for ([_]Metrics{ cells, pixels }) |measure| {
        var probe: Probe(Spinners) = try .init(measure, .{});
        defer probe.deinit();
        _ = try probe.frame_at(0, screen);
        const frame = try probe.frame_at(200, screen);
        try std.testing.expect(probe.recorded_has("icon=refresh"));
        var turns: u32 = 0;
        for (frame.commands) |item| {
            if (item.kind != .text) continue;
            const data = frame.user_data(&item) orelse continue;
            if (data.icon != .refresh) continue;
            turns += 1;
            // At 200 ms the clock has completed six 33 ms paint intervals.
            const radians: f32 = 2 * std.math.pi * (198.0 / 800.0);
            const expected = if (measure.unit == .cell) 0 else radians;
            try std.testing.expectApproxEqAbs(expected, data.rotation, 0.001);
        }
        try std.testing.expectEqual(1, turns);
        try std.testing.expectEqual(measure.unit == .pixel, frame.wake_at_ms != null);
    }
}
const Ring = struct {
    value: f32 = 0.75,
    name: []const u8 = "Upload status",

    pub fn run(ring: *const Ring, ctx: *Context) @import("ymui").Canvas.Error!void {
        try progress.progress_ring_begin(ctx, @src(), ring.value, .{
            .tag = "progress_ring",
            .tone = .success,
            .accessible_label = ring.name,
        });
        defer progress.progress_ring_end(ctx);
        _ = try element.label(ctx, @src(), "75%", .{ .tag = "progress_inner", .wrap = .none });
    }
};

fn has_progress_name(frame: *const command.Frame, id: Id, name: []const u8) bool {
    for (frame.data) |data| {
        if (data.id != id or data.semantic != .progress) continue;
        if (std.mem.eql(u8, name, frame.bytes(data.label))) return true;
    }
    return false;
}

test "ymui progress: a ring centers custom content in pixels and retains it in cells" {
    for ([_]Metrics{ pixels, cells }) |frame_metrics| {
        var probe = try Probe(*const Ring).init(frame_metrics, .{});
        defer probe.deinit();
        const ring: Ring = .{};
        _ = try probe.settle(&ring);
        const outer = try probe.box_of("progress_ring");
        const content = try probe.box_of("progress_inner");
        try std.testing.expectApproxEqAbs(outer.center().x, content.center().x, 0.01);
        try std.testing.expectApproxEqAbs(outer.center().y, content.center().y, 0.01);
        const frame = try probe.frame_at(0, &ring);
        const progress_id = try probe.id_of("progress_ring");
        try std.testing.expect(has_progress_name(&frame, progress_id, ring.name));
        if (frame_metrics.unit == .pixel) {
            try std.testing.expectEqual(outer.width, outer.height);
            try std.testing.expectEqual(2, frame.shapes.len);
            try std.testing.expectEqual(.success, frame.shapes[1].paint.fill);
        } else {
            try std.testing.expectEqual(0, frame.shapes.len);
            try std.testing.expectEqual(outer, content);
        }
    }
}

test "ymui progress: a ring clamps the value and names a zero value without a label" {
    var probe = try Probe(*const Ring).init(pixels, .{});
    defer probe.deinit();
    var ring: Ring = .{ .value = std.math.nan(f32), .name = "" };
    _ = try probe.settle(&ring);
    const empty = try probe.frame_at(0, &ring);
    try std.testing.expectEqual(1, empty.shapes.len);
    const progress_id = try probe.id_of("progress_ring");
    try std.testing.expect(has_progress_name(&empty, progress_id, "0%"));
    ring.value = 2;
    const full = try probe.frame_at(16, &ring);
    try std.testing.expectEqual(2, full.shapes.len);
    try std.testing.expectEqual(full.shapes[0].points.len, full.shapes[1].points.len);
}
