//! Bounded charts drawn on a canvas. Inputs are borrowed for the duration of the call.
const std = @import("std");
const Canvas = @import("canvas.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const plot = @import("plot.zig");
const ColorToken = @import("command.zig").ColorToken;
const Key = @import("id.zig").Key;

pub const SERIES_MAX = 8;
pub const POINTS_PER_SERIES_MAX = 2048;

/// Series colors in theme order. These tokens also exist in terminal themes.
pub const palette: [SERIES_MAX]ColorToken = .{
    .accent, .success, .warning, .danger, .muted, .strong, .border_focus, .off,
};

pub const Series = struct {
    name: []const u8 = "",
    /// An empty x slice uses zero-based indices.
    x: []const f64 = &.{},
    y: []const f64,
};

pub const Data = union(enum) { line: []const Series };

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: element.Sizing = .grow,
    /// Null uses a default expressed in text lines.
    height: ?element.Sizing = null,
    x_scale: ?plot.Scale = null,
    y_scale: ?plot.Scale = null,
};

pub const Error = Canvas.Error || plot.Error || error{ TooManySeries, TooManyPoints, InvalidData };

const Bounds = struct {
    x: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) },
    y: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) },

    fn empty(bounds: Bounds) bool {
        return bounds.y.start > bounds.y.end;
    }
};

fn include(span: *plot.Span, value: f64) void {
    span.start = @min(span.start, value);
    span.end = @max(span.end, value);
}

fn x_at(series: Series, index: usize) f64 {
    return if (series.x.len == 0) @floatFromInt(index) else series.x[index];
}

fn series_bounds(series: []const Series) Error!Bounds {
    if (series.len > SERIES_MAX) return error.TooManySeries;
    var bounds: Bounds = .{};
    for (series) |item| {
        if (item.y.len > POINTS_PER_SERIES_MAX) return error.TooManyPoints;
        if (item.x.len != 0 and item.x.len != item.y.len) return error.InvalidData;
        for (item.y, 0..) |y, i| {
            const x = x_at(item, i);
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidData;
            include(&bounds.x, x);
            include(&bounds.y, y);
        }
    }
    return bounds;
}

const Mapping = struct {
    box: Canvas.Rect,
    x: plot.Scale,
    y: plot.Scale,

    fn point(mapping: Mapping, x: f64, y: f64) Error!Canvas.Point {
        const box = mapping.box;
        const unit: plot.Span = .{ .start = 0, .end = 1 };
        const px = std.math.clamp(try mapping.x.map(x, unit), 0, 1);
        const py = std.math.clamp(try mapping.y.map(y, unit), 0, 1);
        return .{
            .x = box.x + box.width * @as(f32, @floatCast(px)),
            .y = box.y + box.height * @as(f32, @floatCast(1 - py)),
        };
    }
};

pub fn chart(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    data: Data,
    options: Options,
) Error!void {
    const series = data.line;
    const bounds = try series_bounds(series);
    var label_buffer: [192]u8 = undefined;
    const label = accessible_label(series.len, bounds, &label_buffer);
    const canvas = try Canvas.canvas_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = options.width,
        .height = options.height orelse .{ .fixed = 10 * ctx.metrics.line },
        .label = label,
    });
    defer Canvas.canvas_end(ctx);
    const box = canvas.rect() orelse return;
    if (box.width <= 0 or box.height <= 0) return;
    const local: Canvas.Rect = .{ .width = box.width, .height = box.height };
    if (bounds.empty()) {
        return canvas.text(local.center(), "No data", .{ .anchor = .middle, .baseline = .middle });
    }
    const mapping: Mapping = .{
        .box = local,
        .x = options.x_scale orelse .{ .linear = bounds.x },
        .y = options.y_scale orelse .{ .linear = bounds.y },
    };
    try canvas.clip_push(local);
    defer canvas.clip_pop();
    const budget = Canvas.POINTS_MAX / SERIES_MAX;
    for (series, palette[0..series.len]) |item, color| {
        var points: [POINTS_PER_SERIES_MAX]Canvas.Point = undefined;
        for (points[0..item.y.len], item.y, 0..) |*point, y, i| {
            point.* = try mapping.point(x_at(item, i), y);
        }
        const selected = decimate(points[0..item.y.len], local, budget);
        if (selected.len == 1) {
            try canvas.circle(selected[0], 0.5, .{ .fill = color });
        } else if (selected.len > 1) {
            try canvas.polyline(selected, .{ .color = color });
        }
    }
}

fn accessible_label(count: usize, bounds: Bounds, buffer: *[192]u8) []const u8 {
    if (bounds.empty()) return "Chart: No data";
    return std.mem.print(buffer, "Chart: {d} series; x {e} to {e}; y {e} to {e}", .{
        count, bounds.x.start, bounds.x.end, bounds.y.start, bounds.y.end,
    }) catch unreachable;
}

fn less_than(_: void, a: Canvas.Point, b: Canvas.Point) bool {
    return a.x < b.x;
}

/// Keep the two extrema in each occupied bucket, in x order. Sort only when reducing.
fn decimate(points: []Canvas.Point, box: Canvas.Rect, budget: usize) []const Canvas.Point {
    std.debug.assert(points.len <= POINTS_PER_SERIES_MAX);
    std.debug.assert(budget >= 2);
    if (points.len <= budget) return points;
    std.mem.sort(Canvas.Point, points, {}, less_than);
    const buckets: f32 = @min(@max(1, @ceil(box.width)), @as(f32, @floatFromInt(budget / 2)));
    var output: usize = 0;
    var first: usize = 0;
    var low: usize = 0;
    var high: usize = 0;
    var previous = bucket_of(points[0].x, box, buckets);
    for (1..points.len + 1) |i| {
        const bucket = if (i < points.len) bucket_of(points[i].x, box, buckets) else buckets;
        if (bucket == previous) {
            if (points[i].y < points[low].y) low = i;
            if (points[i].y > points[high].y) high = i;
            continue;
        }
        const a = points[@min(low, high)];
        const b = points[@max(low, high)];
        points[output] = a;
        output += 1;
        if (low != high) {
            points[output] = b;
            output += 1;
        }
        std.debug.assert(output <= i);
        first = i;
        low = first;
        high = first;
        previous = bucket;
    }
    std.debug.assert(output <= budget);
    return points[0..output];
}

fn bucket_of(x: f32, box: Canvas.Rect, buckets: f32) f32 {
    return std.math.clamp(@floor((x - box.x) / box.width * buckets), 0, buckets - 1);
}
