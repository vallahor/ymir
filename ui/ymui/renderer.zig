//! The renderer contract. A renderer is a type; the ui layer takes it as a comptime parameter
//! and `check` gives a compile error that names a missing declaration. No vtable in the frame
//! path.
//!
//! Required: `metrics`, `measure_text`, `begin_frame`, `end_frame`, `events`, `wait`,
//! `clipboard_set` and `title_set`. Optional: `support_*` bool constants (see `Support`).
//! `clipboard_set` returns `context.CopyError!void`: a copy that does not go is an error, and
//! the next build reads it as `Context.copy_failed`.

const std = @import("std");
const metrics = @import("metrics.zig");
const context = @import("context.zig");
const command = @import("command.zig");
const element = @import("element.zig");
const event = @import("event.zig");
const layer = @import("layer.zig");

const log = std.log.scoped(.ymui);

pub const required = [_][]const u8{
    "metrics",
    "measure_text",
    "begin_frame",
    "end_frame",
    "events",
    "wait",
    "clipboard_set",
    "title_set",
};

/// What ended a renderer's wait.
pub const Wake = union(enum) {
    input,
    /// A handle of the wait call is ready: its index.
    handle: u32,
    timeout,
};

/// A frame that asks for the next one gets it after this interval by default (60 Hz).
pub const FRAME_INTERVAL_MS: u64 = 16;
/// Shortest display refresh interval supported for high-refresh displays (250 Hz).
pub const REFRESH_INTERVAL_MIN_MS: u64 = 4;

/// When a frame loop draws: after an event, when the frame's timer is due, or after the frame
/// interval when the frame asked for the next one. Else it waits with no limit.
pub const Schedule = struct {
    wake_at_ms: ?u64 = null,
    input: bool = false,

    pub fn after_frame(frame: *const command.Frame, now_ms: u64) Schedule {
        return after_frame_interval(frame, now_ms, FRAME_INTERVAL_MS);
    }

    pub fn after_frame_interval(
        frame: *const command.Frame,
        now_ms: u64,
        refresh_ms: u64,
    ) Schedule {
        var wake_at_ms = frame.wake_at_ms;
        if (frame.refresh != null) {
            const interval = std.math.clamp(
                refresh_ms,
                REFRESH_INTERVAL_MIN_MS,
                FRAME_INTERVAL_MS,
            );
            const next = now_ms + interval;
            wake_at_ms = if (wake_at_ms) |at| @min(at, next) else next;
        }
        return .{ .wake_at_ms = wake_at_ms };
    }
    pub fn due(schedule: Schedule, now_ms: u64) bool {
        if (schedule.input) return true;
        const at = schedule.wake_at_ms orelse return false;
        return now_ms >= at;
    }

    /// The wait before the next check; null: until an event.
    pub fn timeout_ms(schedule: Schedule, now_ms: u64) ?u32 {
        const at = schedule.wake_at_ms orelse return null;
        if (at <= now_ms) return 0;
        return @intCast(@min(at - now_ms, std.math.maxInt(u32)));
    }
};

/// The first required declaration that `R` lacks, or null.
pub fn missing(comptime R: type) ?[]const u8 {
    for (required) |name| {
        if (!@hasDecl(R, name)) return name;
    }
    return null;
}

pub fn check(comptime R: type) void {
    if (comptime missing(R)) |name| {
        @compileError("renderer " ++ @typeName(R) ++ " has no `" ++ name ++ "`");
    }
}

/// The optional abilities of `R`, from its `support_*` constants (absent is false).
pub fn support(comptime R: type) metrics.Support {
    var result: metrics.Support = .{};
    inline for (@typeInfo(metrics.Support).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "_padding")) continue;
        if (@hasDecl(R, "support_" ++ name)) @field(result, name) = @field(R, "support_" ++ name);
    }
    return result;
}

/// One frame on `renderer`: its metrics, events and text measure in, `build.run(ctx)` for the
/// elements, the commands out to `end_frame`. A build that knows its frame is wrong
/// (`Context.redo_frame`) runs again at once with no new input, and only that second build goes
/// to the renderer: never two redos in a row. reference: src/gui/main.odin:805-808
pub fn run_frame(ctx: *context.Context, renderer: anytype, build: anytype) !command.Frame {
    comptime check(@TypeOf(renderer.*));
    try renderer.begin_frame();
    // A scripted renderer uses its own clipboard, never the desktop's clipboard.
    const memory = @hasDecl(@TypeOf(renderer.*), "clipboard_text");
    const previous = ctx.clipboard;
    if (memory) ctx.clipboard = .{ .memory = renderer.clipboard_text() };
    defer if (memory) {
        ctx.clipboard = previous;
    };
    const no_input: event.EventList = .empty;
    var events = renderer.events();
    const passes_max = 2;
    for (0..passes_max) |pass| {
        try context.begin(ctx, .{
            .metrics = renderer.metrics(),
            .events = events,
            .support_hover = comptime support(@TypeOf(renderer.*)).hover,
            .measure = .of(renderer),
            .now_ms = if (@hasDecl(@TypeOf(renderer.*), "now_ms")) renderer.now_ms() else 0,
            .title_inset = if (@hasDecl(@TypeOf(renderer.*), "title_inset"))
                renderer.title_inset()
            else
                0,
            .pointer_position = if (@hasDecl(@TypeOf(renderer.*), "latest_pointer"))
                renderer.latest_pointer()
            else
                null,
        });
        const observed = @hasDecl(@TypeOf(renderer.*), "zone_start");
        const start = if (observed) renderer.zone_start() else {};
        build.run(ctx) catch |err| {
            const full = Full.of(err) orelse {
                context.cancel(ctx);
                return err;
            };
            if (!ctx.options.draw_on_overflow) {
                context.cancel(ctx);
                return err;
            }
            context.close_overflowed(ctx);
            log_overflow(ctx, full);
            // Without elements there is no room for a notice; the state slots are not elements.
            if (full == .state) state_full_notice(ctx) catch |notice_err| {
                context.close_overflowed(ctx);
                log.warn("the notice of a full state store failed: {t}", .{notice_err});
            };
        };
        if (observed) renderer.zone_end(.app, start);
        const frame = try context.end_observed(ctx, if (observed) renderer else {});
        // The first build's copy and title stand: the second one has no input.
        if (frame.extras.clipboard) |span| {
            renderer.clipboard_set(frame.bytes(span)) catch |err| {
                log.warn("the copy did not reach the clipboard: {t}", .{err});
                ctx.copy_failed_next = .of(err);
            };
        }
        if (frame.extras.title) |span| renderer.title_set(frame.bytes(span));
        if (ctx.redo and pass + 1 < passes_max) {
            events = &no_input;
            continue;
        }
        try renderer.end_frame(&frame);
        if (@hasDecl(@TypeOf(renderer.*), "drag_set")) renderer.drag_set(frame.extras.drag);
        return frame;
    }
    unreachable;
}

/// A full store that a frame survives: it draws what fits. The next frame starts with the slots
/// that this one did not use.
const Full = enum {
    elements,
    state,

    fn of(err: anyerror) ?Full {
        return switch (err) {
            error.ElementsFull => .elements,
            error.StateFull => .state,
            else => null,
        };
    }
};

pub const STATE_FULL_TAG = "state_full_notice";
const STATE_FULL_TEXT = "Too many items to draw. Some controls are hidden: open another view.";

/// Tells the user why the frame is cut. It uses no state slot.
fn state_full_notice(ctx: *context.Context) context.Error!void {
    _ = try layer.Overlay.new().layer(.toast).placement(.bottom).occlusion(.except_scroll).card(.{
        .tag = STATE_FULL_TAG,
        .padding = .md,
        .fill = .raised,
        .border = .thin,
        .radius = .card,
    }).begin(ctx, @src());
    defer layer.Overlay.end(ctx);
    _ = try element.label(ctx, @src(), STATE_FULL_TEXT, .{ .color = .warning });
}

fn log_overflow(ctx: *context.Context, full: Full) void {
    if (ctx.overflow_logged) return;
    ctx.overflow_logged = true;
    if (full == .state) {
        log.warn("the frame is out of state slots; it draws what fits", .{});
        return;
    }
    const elements_max = ctx.options.elements_max;
    if (ctx.overflow_source) |src| {
        log.warn("{s}:{d}:{d}: the frame is out of elements ({d}); it draws what fits", .{
            src.file, src.line, src.column, elements_max,
        });
    } else log.warn("the frame is out of elements ({d}); it draws what fits", .{elements_max});
}

pub const ImageFallback = struct {
    fill: command.Command,
    caption: command.Command,
    clip: command.Command,
};

/// Substitute theme-colored drawing commands without changing the viewport or its layout.
pub fn image_fallback(
    item: *const command.Command,
    image: command.Image,
    unit: metrics.Unit,
) ?ImageFallback {
    const fallback = image.fallback orelse return null;
    const box = fallback.box;
    const size = fallback.text_size;
    const caption_box: metrics.Rect = switch (unit) {
        .cell => @import("cells.zig").image_caption_box(box, size),
        .pixel => .{
            .x = box.x + @max(0, box.width - size.width) / 2,
            .y = box.y + @max(0, box.height - size.height) / 2,
            .width = @min(size.width, box.width),
            .height = size.height,
        },
    };
    return .{
        .fill = .{ .box = box, .data = item.data, .z = item.z, .kind = .{ .rectangle = .{
            .color = image.color,
            .radius = fallback.radius,
        } } },
        .caption = .{ .box = caption_box, .z = item.z, .kind = .{ .text = .{
            .text = fallback.text,
            .color = fallback.text_color,
        } } },
        .clip = .{ .box = box, .z = item.z, .kind = .{ .scissor_start = .{
            .horizontal = true,
            .vertical = true,
        } } },
    };
}

pub fn intersection(left: metrics.Rect, right: metrics.Rect) metrics.Rect {
    const x = @max(left.x, right.x);
    const y = @max(left.y, right.y);
    return .{
        .x = x,
        .y = y,
        .width = @max(0, @min(left.x + left.width, right.x + right.width) - x),
        .height = @max(0, @min(left.y + left.height, right.y + right.height) - y),
    };
}

/// Preserve the source transform when drawing only the visible part of an image.
pub fn crop_uv(uv: metrics.Rect, full: metrics.Rect, part: metrics.Rect) metrics.Rect {
    std.debug.assert(full.width > 0);
    std.debug.assert(full.height > 0);
    const horizontal = uv.width / full.width;
    const vertical = uv.height / full.height;
    return .{
        .x = uv.x + (part.x - full.x) * horizontal,
        .y = uv.y + (part.y - full.y) * vertical,
        .width = part.width * horizontal,
        .height = part.height * vertical,
    };
}

/// A circle mask expressed in device rows to keep the image transform backend-independent.
pub const CircleBands = struct {
    const BANDS_MAX = 128;

    center: metrics.Point,
    radius: f32,
    count: u32,

    pub fn init(box: metrics.Rect, density: f32) CircleBands {
        const side = @min(box.width, box.height);
        if (side <= 0 or !std.math.isFinite(side)) {
            return .{ .center = box.center(), .radius = 0, .count = 0 };
        }
        const pixels = @ceil(side * @max(density, 1));
        return .{
            .center = box.center(),
            .radius = side / 2,
            .count = @intFromFloat(@min(pixels, BANDS_MAX)),
        };
    }

    pub fn at(bands: CircleBands, row: u32) metrics.Rect {
        std.debug.assert(row < bands.count);
        const count: f32 = @floatFromInt(bands.count);
        const index: f32 = @floatFromInt(row);
        const height = 2 * bands.radius / count;
        const y = (index + 0.5) * height - bands.radius;
        const half_width = @sqrt(@max(0, bands.radius * bands.radius - y * y));
        return .{
            .x = bands.center.x - half_width,
            .y = bands.center.y - bands.radius + index * height,
            .width = 2 * half_width,
            .height = height,
        };
    }
};

const Point = metrics.Point;
const PathPaint = command.ShapePaint;
const POINTS_MAX = @import("canvas.zig").POINTS_MAX;
const SPANS_MAX = 3 * POINTS_MAX;

pub const Interval = struct {
    left: f32,
    right: f32,

    fn less(_: void, a: Interval, b: Interval) bool {
        return a.left < b.left;
    }
};

const Crossing = struct {
    x: f32,
    direction: i2,

    fn less(_: void, a: Crossing, b: Crossing) bool {
        return a.x < b.x;
    }
};

/// Horizontal spans in shape-local units. The same fill and stroke rules serve both outputs.
pub const ShapeRow = struct {
    edges: [POINTS_MAX]Crossing = undefined,
    spans: [SPANS_MAX]Interval = undefined,
    len: u16 = 0,
    clip: Interval = undefined,

    fn add(row: *ShapeRow, left: f32, right: f32) void {
        const first = @max(left, row.clip.left);
        const end = @min(right, row.clip.right);
        if (first >= end or row.len == SPANS_MAX) return;
        row.spans[row.len] = .{ .left = first, .right = end };
        row.len += 1;
    }

    pub fn fill(row: *ShapeRow, points: []const Point, y: f32, clip: Interval) []const Interval {
        std.debug.assert(points.len <= POINTS_MAX);
        row.len = 0;
        row.clip = clip;
        if (points.len < 3) return row.spans[0..0];
        var count: u16 = 0;
        var a = points[points.len - 1];
        for (points) |b| {
            if (crossing(a, b, y)) |x| {
                row.edges[count] = .{ .x = x, .direction = if (a.y < b.y) 1 else -1 };
                count += 1;
            }
            a = b;
        }
        const edges = row.edges[0..count];
        std.mem.sortUnstable(Crossing, edges, {}, Crossing.less);
        var winding: i16 = 0;
        var start: f32 = 0;
        for (edges) |edge| {
            if (winding == 0) start = edge.x;
            winding += edge.direction;
            if (winding == 0) row.add(start, edge.x);
        }
        std.debug.assert(winding == 0);
        return row.spans[0..row.len];
    }

    pub fn stroke(
        row: *ShapeRow,
        points: []const Point,
        paint: PathPaint,
        y: f32,
        clip: Interval,
        pitch: f32,
    ) []const Interval {
        std.debug.assert(points.len <= POINTS_MAX);
        std.debug.assert(pitch > 0);
        row.len = 0;
        row.clip = clip;
        if (points.len < 2 or paint.width <= 0) return row.spans[0..0];
        const radius = paint.width / 2;
        // Dashes smaller than a sample do not have stable visible gaps. Keep their line solid.
        const dash: ?command.Dash = if (paint.dash) |dash|
            if (dash.on + dash.off >= pitch) dash else null
        else
            null;
        var phase: f64 = 0;
        const segments = points.len - @intFromBool(!paint.closed);
        for (0..segments) |i| {
            const a = points[i];
            const b = points[(i + 1) % points.len];
            const dx = b.x - a.x;
            const dy = b.y - a.y;
            const length = @sqrt(dx * dx + dy * dy);
            if (length <= 0) continue;
            const ux = dx / length;
            const uy = dy / length;
            if (i > 0 and joined(dash, phase)) row.join(a, y, radius);
            if (y >= @min(a.y, b.y) - radius and y < @max(a.y, b.y) + radius) {
                const normal: Point = .{ .x = -uy * radius, .y = ux * radius };
                if (quad_row(a, b, normal, y)) |span| {
                    if (dash) |pattern| {
                        row.dashed(span, a, ux, uy * (y - a.y), phase, pattern);
                    } else row.add(span.left, span.right);
                }
            }
            if (dash) |pattern| phase = @mod(phase + length, period(pattern));
        }
        if (paint.closed and (dash == null or joined(dash, phase))) row.join(points[0], y, radius);
        return row.merge();
    }

    fn join(row: *ShapeRow, center: Point, y: f32, radius: f32) void {
        const dy = y - center.y;
        if (@abs(dy) >= radius) return;
        const half = @sqrt(radius * radius - dy * dy);
        row.add(center.x - half, center.x + half);
    }

    fn dashed(
        row: *ShapeRow,
        span: Interval,
        a: Point,
        ux: f32,
        shift: f32,
        phase: f64,
        dash: command.Dash,
    ) void {
        const left = @max(span.left, row.clip.left);
        const right = @min(span.right, row.clip.right);
        if (left >= right) return;
        const start = phase + @as(f64, ux) * (@as(f64, left) - a.x) + shift;
        const end = phase + @as(f64, ux) * (@as(f64, right) - a.x) + shift;
        const cycle = period(dash);
        if (start == end) {
            if (@mod(start, cycle) < dash.on) row.add(left, right);
            return;
        }
        const lower = @min(start, end);
        const upper = @max(start, end);
        var band = lower - @mod(lower, cycle);
        // At most one interval per sample pitch across the clip, plus the two edge intervals.
        for (0..SPANS_MAX) |_| {
            if (band >= upper or row.len == SPANS_MAX) break;
            const on_end = @min(upper, band + dash.on);
            const on_start = @max(lower, band);
            if (on_start < on_end) {
                const x0: f32 = @floatCast(left + (on_start - start) / ux);
                const x1: f32 = @floatCast(left + (on_end - start) / ux);
                row.add(@min(x0, x1), @max(x0, x1));
            }
            band += cycle;
        }
    }

    fn merge(row: *ShapeRow) []const Interval {
        const spans = row.spans[0..row.len];
        std.mem.sortUnstable(Interval, spans, {}, Interval.less);
        var count: u16 = 0;
        for (spans) |span| {
            if (count > 0 and span.left <= row.spans[count - 1].right) {
                const prior = &row.spans[count - 1];
                prior.right = @max(prior.right, span.right);
            } else {
                row.spans[count] = span;
                count += 1;
            }
        }
        return row.spans[0..count];
    }
};

fn period(dash: command.Dash) f64 {
    return @as(f64, dash.on) + dash.off;
}

fn joined(dash: ?command.Dash, phase: f64) bool {
    const pattern = dash orelse return true;
    return phase > 0 and phase < pattern.on;
}

fn crossing(a: Point, b: Point, y: f32) ?f32 {
    const lo, const hi = if (a.y < b.y) .{ a, b } else .{ b, a };
    if (y < lo.y or y >= hi.y) return null;
    return lo.x + (hi.x - lo.x) * ((y - lo.y) / (hi.y - lo.y));
}

fn quad_row(a: Point, b: Point, n: Point, y: f32) ?Interval {
    const vertices = [_]Point{
        .{ .x = a.x - n.x, .y = a.y - n.y },
        .{ .x = b.x - n.x, .y = b.y - n.y },
        .{ .x = b.x + n.x, .y = b.y + n.y },
        .{ .x = a.x + n.x, .y = a.y + n.y },
    };
    var left: f32 = std.math.inf(f32);
    var right: f32 = -left;
    for (vertices, 0..) |from, i| {
        if (crossing(from, vertices[(i + 1) % vertices.len], y)) |x| {
            left = @min(left, x);
            right = @max(right, x);
        }
    }
    return if (left < right) .{ .left = left, .right = right } else null;
}

test "ymui renderer: the check names a missing declaration" {
    const NoWait = struct {
        pub fn metrics() void {}
        pub fn measure_text() void {}
        pub fn begin_frame() void {}
        pub fn end_frame() void {}
        pub fn events() void {}
        pub fn clipboard_set() void {}
        pub fn title_set() void {}
    };
    try std.testing.expectEqualStrings("wait", comptime missing(NoWait).?);
    try std.testing.expectEqualStrings("metrics", comptime missing(struct {}).?);
    const WithMouse = struct {
        pub const support_mouse = true;
        pub const support_images = false;
    };
    const flags = support(WithMouse);
    try std.testing.expect(flags.mouse);
    try std.testing.expect(!flags.images);
    try std.testing.expect(!flags.hover);
}
