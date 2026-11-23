//! Bounded charts drawn on a canvas. Inputs are borrowed for the duration of the call.
const std = @import("std");
const Canvas = @import("canvas.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const plot = @import("plot.zig");
const ColorToken = @import("command.zig").ColorToken;
const tooltip = @import("tooltip.zig");
const Point = Canvas.Point;
const Rect = Canvas.Rect;
const Key = @import("id.zig").Key;

pub const SERIES_MAX = 8;
pub const POINTS_PER_SERIES_MAX = 2048;
pub const BINS_MAX = 64;
pub const SIDE_MAX = 64;
const PIE_SLICES_MAX = 64;
const HEAT_BATCH = Canvas.OPS_MAX - 96;
const MARK_OPS_MAX = Canvas.OPS_MAX - 96;
const MARK_POINTS_MAX = Canvas.POINTS_MAX - 2 * (2 * plot.TICKS_MAX + 2);
comptime {
    std.debug.assert(plot.LEGEND_MAX == SERIES_MAX);
    // 24 grid ops, 24 tick labels, three titles, 16 legend ops, clips, and hover.
    std.debug.assert(4 * plot.TICKS_MAX + 2 * SERIES_MAX + 12 < 96);
}

/// Fallbacks for chart_1 through chart_8. They also exist in terminal themes.
pub const palette: [SERIES_MAX]ColorToken = .{
    .accent, .success, .warning, .danger, .muted, .strong, .border_focus, .off,
};

pub const Series = struct {
    name: []const u8 = "",
    /// An empty x slice uses zero-based indices.
    x: []const f64 = &.{},
    y: []const f64,
};

pub const Histogram = struct {
    values: []const f64,
    /// Null chooses a bin count from the sample count. Edges, when set, take priority.
    bins: ?u8 = null,
    /// Strictly increasing edges; the last edge belongs to the last bin.
    /// Samples outside these edges do not count.
    edges: []const f64 = &.{},
};

pub const Heatmap = struct {
    columns: u8,
    rows: u8,
    /// Row-major, starting with the bottom row (the y-axis origin).
    values: []const f64,
    low: ColorToken = .surface,
    high: ColorToken = .accent,
};

pub const Data = union(enum) {
    line: []const Series,
    area: []const Series,
    bar: []const Series,
    scatter: []const Series,
    /// Radial charts use one series; the x category scale can name the slices.
    /// Slice 64 combines the rest of a longer series under the name "Other".
    pie: Series,
    donut: Series,
    sparkline: []const Series,
    histogram: Histogram,
    heatmap: Heatmap,
};

pub const PointMark = enum { circle, square, triangle };
pub const Orientation = enum { vertical, horizontal };
pub const LegendMode = enum { auto, show, hide };

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: element.Sizing = .grow,
    /// Null uses a default expressed in text lines.
    height: ?element.Sizing = null,
    x_scale: ?plot.Scale = null,
    y_scale: ?plot.Scale = null,
    title: []const u8 = "",
    x_label: []const u8 = "",
    y_label: []const u8 = "",
    axes: bool = true,
    legend: LegendMode = .auto,
    disabled: bool = false,
    tab_index: u16 = 0,
    smooth: bool = false,
    /// Stacks share x positions. Positive and negative values use separate stacks.
    stacked: bool = false,
    area_alpha: f32 = 0.32,
    orientation: Orientation = .vertical,
    point_mark: PointMark = .circle,
    slice_label_angle: f32 = std.math.pi / 9.0,
};

pub const Error = context.Error || plot.Error || error{
    TooManySeries,
    TooManyPoints,
    InvalidData,
    OutOfMemory,
    InvalidGeometry,
    LegendTooLong,
};
const DrawError = Error || Canvas.Error;

pub const Hit = struct { series: u8, point: u16 };
pub const Result = struct {
    /// Local canvas coordinates, even when scrolled or nested in another box.
    area: Rect = .{},
    hovered: ?Hit = null,
};

const Kind = std.meta.Tag(Data);
const View = struct {
    kind: Kind,
    series: []const Series = &.{},
    histogram_edges: []const f64 = &.{},
    heat: ?Heatmap = null,

    fn radial(view: View) bool {
        return view.kind == .pie or view.kind == .donut;
    }

    fn stacked(view: View, options: Options) bool {
        return options.stacked and (view.kind == .bar or view.kind == .area);
    }

    fn horizontal(view: View, options: Options) bool {
        return view.kind == .bar and options.orientation == .horizontal;
    }

    fn count(view: View) usize {
        if (view.heat != null) return 1;
        return view.series.len;
    }

    fn point_count(view: View, series: usize) usize {
        if (view.heat) |heat| return heat.values.len;
        const len = view.series[series].y.len;
        return if (view.radial()) @min(len, PIE_SLICES_MAX) else len;
    }
};

const Bounds = struct {
    x: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) },
    y: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) },
    value: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) },
    slots: u16 = 0,
    active: u8 = 0,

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

fn series_bounds(view: View, options: Options) Error!Bounds {
    if (view.heat) |heat| return heat_bounds(heat);
    const series = view.series;
    if (series.len > SERIES_MAX) return error.TooManySeries;
    var bounds: Bounds = .{};
    for (series, 0..) |item, s| {
        if (item.y.len > POINTS_PER_SERIES_MAX) return error.TooManyPoints;
        if (item.x.len != 0 and item.x.len != item.y.len) return error.InvalidData;
        if (item.y.len == 0) continue;
        bounds.active += 1;
        bounds.slots = @max(bounds.slots, @as(u16, @intCast(item.y.len)));
        for (item.y, 0..) |y, i| {
            const x = x_at(item, i);
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidData;
            if (view.radial() and y < 0) return error.InvalidData;
            if (options.x_scale) |scale| {
                if (scale == .log and x <= 0) return error.InvalidValue;
            }
            if (options.y_scale) |scale| {
                if (scale == .log and y <= 0) return error.InvalidValue;
            }
            include(&bounds.x, x);
            include(&bounds.value, y);
            const span = try stack_span(series, s, i, view.stacked(options));
            include(&bounds.y, span.end);
            if (view.kind == .bar or view.kind == .area or view.kind == .histogram) {
                include(&bounds.y, span.start);
            }
        }
    }
    if (view.radial() and !(bounds.y.end > 0)) return .{};
    if (view.kind == .histogram and !bounds.empty()) {
        const edges = view.histogram_edges;
        bounds.x = .{ .start = edges[0], .end = edges[edges.len - 1] };
    }
    return bounds;
}

fn stack_span(series: []const Series, s: usize, i: usize, stacked: bool) Error!plot.Span {
    const value = series[s].y[i];
    if (!stacked) return .{ .start = 0, .end = value };
    var base: f128 = 0;
    const x = x_at(series[s], i);
    std.debug.assert(s < SERIES_MAX);
    for (series[0..s]) |previous| {
        if (i >= previous.y.len) continue;
        if (x_at(previous, i) != x) return error.InvalidData;
        const add = previous.y[i];
        if ((value < 0) == (add < 0)) base += add;
    }
    return .{ .start = saturate(base), .end = saturate(base + value) };
}

fn saturate(value: f128) f64 {
    const limit = std.math.floatMax(f64);
    return @floatCast(std.math.clamp(value, -limit, limit));
}

fn heat_bounds(heat: Heatmap) Error!Bounds {
    if (heat.columns > SIDE_MAX or heat.rows > SIDE_MAX) return error.InvalidData;
    if (heat.values.len != @as(usize, heat.columns) * heat.rows) return error.InvalidData;
    if (heat.values.len == 0) return .{};
    var bounds: Bounds = .{
        .x = band(heat.columns),
        .y = band(heat.rows),
        .active = 1,
    };
    for (heat.values) |value| {
        if (!std.math.isFinite(value)) return error.InvalidData;
        include(&bounds.value, value);
    }
    return bounds;
}

fn band(count: usize) plot.Span {
    return .{ .start = -0.5, .end = number(count) - 0.5 };
}

fn number(value: usize) f64 {
    return @floatFromInt(value);
}

fn scalar(value: usize) f32 {
    return @floatFromInt(value);
}

const Mapping = struct {
    box: Rect,
    x: plot.Scale,
    y: plot.Scale,
    horizontal: bool = false,

    fn point(mapping: Mapping, x: f64, y: f64) Error!Point {
        const box = mapping.box;
        const px = try mapping.x.unit_part(if (mapping.horizontal) y else x);
        const py = try mapping.y.unit_part(if (mapping.horizontal) x else y);
        return .{
            .x = box.x + box.width * @as(f32, @floatCast(px)),
            .y = box.y + box.height * @as(f32, @floatCast(1 - py)),
        };
    }

    fn value_scale(mapping: Mapping) plot.Scale {
        return if (mapping.horizontal) mapping.x else mapping.y;
    }

    fn base(mapping: Mapping, value: f64) Error!f64 {
        const scale = mapping.value_scale();
        if (scale != .log) return value;
        if (value > 0) return value;
        const span = try scale.domain();
        return @min(span.start, span.end);
    }

    fn category_coord(mapping: Mapping, p: Point) f32 {
        return if (mapping.horizontal) p.y else p.x;
    }

    fn value_coord(mapping: Mapping, p: Point) f32 {
        return if (mapping.horizontal) p.x else p.y;
    }
};

pub fn chart(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    data: Data,
    options: Options,
) Error!Result {
    return draw_chart(ctx, src, data, options) catch |err| switch (err) {
        // The mark budget fits each canvas. A shared frame can still run out of room.
        error.CanvasFull => error.CommandsFull,
        else => |rest| return rest,
    };
}

fn draw_chart(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    data: Data,
    options: Options,
) DrawError!Result {
    var bins: Bins = undefined;
    var single: [1]Series = undefined;
    var view: View = .{ .kind = data };
    switch (data) {
        .line, .area, .bar, .scatter, .sparkline => |series| view.series = series,
        .pie, .donut => |series| {
            single[0] = series;
            view.series = &single;
        },
        .histogram => |hist| {
            bins = try Bins.init(hist);
            if (hist.values.len != 0) {
                single[0] = .{
                    .name = "Frequency",
                    .x = bins.centers[0..bins.len],
                    .y = bins.counts[0..bins.len],
                };
                view.series = &single;
                view.histogram_edges = bins.edges[0 .. @as(usize, bins.len) + 1];
            }
        },
        .heatmap => |heat| view.heat = heat,
    }
    if (!(options.area_alpha >= 0 and options.area_alpha <= 1)) return error.InvalidData;
    if (!(options.slice_label_angle >= 0 and options.slice_label_angle <= std.math.tau)) {
        return error.InvalidData;
    }
    const bounds = try series_bounds(view, options);
    const height: element.Sizing = options.height orelse .{
        .fixed = ctx.metrics.line * @as(f32, if (data == .sparkline) 2 else 10),
    };
    if (view.heat) |heat| {
        if (heat.values.len > HEAT_BATCH) {
            _ = try element.box_begin(ctx, src, .{
                .key = options.key,
                .width = options.width,
                .height = height,
            });
            defer element.box_end(ctx);
            var child = options;
            child.width = .grow;
            child.height = .grow;
            return draw_view(ctx, src, view, bounds, .grow, child);
        }
    }
    return draw_view(ctx, src, view, bounds, height, options);
}

const Drawing = struct {
    mapping: Mapping,
    layout_options: plot.LayoutOptions,
    geometry: plot.Layout,
    buckets: Radial,
};

fn draw_view(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    view: View,
    bounds: Bounds,
    height: element.Sizing,
    options: Options,
) DrawError!Result {
    var label_buffer: [256]u8 = undefined;
    const label = accessible_label(view, bounds, &label_buffer);
    var result: Result = .{};
    var cursor: ?Point = null;
    var screen: Rect = undefined;
    {
        const canvas = try Canvas.canvas_begin(ctx, src, .{
            .key = options.key,
            .tag = options.tag,
            .width = options.width,
            .height = height,
            .label = label,
        });
        defer Canvas.canvas_end(ctx);
        const interaction = try element.interact(ctx, src, canvas.id, .{
            .disabled = options.disabled or bounds.empty(),
            .tab_index = options.tab_index,
            .tab = .field,
            .click = false,
        });
        const box = canvas.rect() orelse return result;
        if (box.width <= 0 or box.height <= 0) return result;
        screen = box;
        const local: Rect = .{ .width = box.width, .height = box.height };
        var entries: [SERIES_MAX]plot.Legend = undefined;
        const drawing = try prepare_drawing(ctx, local, view, bounds, options, &entries);
        result.area = drawing.geometry.area;
        if (bounds.empty()) {
            try drawing.geometry.labels(canvas, drawing.layout_options);
            try plot.empty(canvas, result.area);
            return result;
        }
        if (result.area.width <= 0 or result.area.height <= 0) return result;
        result.hovered, cursor = try interact(canvas, src, interaction, view, drawing, options);
        try draw_marks(canvas, view, bounds, drawing, options, cursor);
        try drawing.geometry.labels(canvas, drawing.layout_options);
        if (interaction.ring) {
            try canvas.draw_rect(local, .{
                .stroke = .focus,
                .stroke_width = @floatFromInt(ctx.metrics.border(.focus)),
            });
        }
    }
    if (view.heat) |heat| {
        for (1..@divCeil(heat.values.len, HEAT_BATCH)) |index| {
            const last = (index + 1) * HEAT_BATCH >= heat.values.len;
            const active = if (last) cursor else null;
            try heat_layer(ctx, screen, heat, bounds.value, result.area, index, active);
        }
    }
    return result;
}

fn prepare_drawing(
    ctx: *const context.Context,
    box: Rect,
    view: View,
    bounds: Bounds,
    options: Options,
    entries: *[SERIES_MAX]plot.Legend,
) DrawError!Drawing {
    const horizontal = view.horizontal(options);
    const legend = switch (options.legend) {
        .auto => bounds.active > 1,
        .show => true,
        .hide => false,
    };
    const inline_plot = view.kind == .sparkline;
    const axes = options.axes and !inline_plot and !view.radial() and !bounds.empty();
    var x: plot.Scale = options.x_scale orelse .{ .linear = default_x(view, bounds) };
    var y: plot.Scale = options.y_scale orelse .{ .linear = bounds.y };
    if (horizontal) std.mem.swap(plot.Scale, &x, &y);
    var count: u8 = 0;
    if (legend and !inline_plot) {
        for (view.series, 0..) |series, s| {
            if (series.name.len == 0 or series.y.len == 0) continue;
            entries[count] = .{ .name = series.name, .color = palette[s] };
            count += 1;
        }
    }
    const layout_options: plot.LayoutOptions = .{
        .title = if (inline_plot) "" else options.title,
        .x = if (axes) .{
            .scale = x,
            .name = if (horizontal) options.y_label else options.x_label,
        } else null,
        .y = if (axes) .{
            .scale = y,
            .name = if (horizontal) options.x_label else options.y_label,
        } else null,
        .legend = entries[0..count],
    };
    const geometry = try plot.axis_layout(ctx, box, layout_options);
    return .{
        .mapping = .{ .box = geometry.area, .x = x, .y = y, .horizontal = horizontal },
        .layout_options = layout_options,
        .geometry = geometry,
        .buckets = if (view.radial() and !bounds.empty()) Radial.init(view.series[0].y) else .{},
    };
}

fn default_x(view: View, bounds: Bounds) plot.Span {
    if (view.kind != .bar) return bounds.x;
    for (view.series) |item| {
        if (item.x.len != 0) {
            const span = @as(f128, bounds.x.end) - bounds.x.start;
            const step = span / @max(1, number(bounds.slots - 1));
            return .{
                .start = saturate(bounds.x.start - step / 2),
                .end = saturate(bounds.x.end + step / 2),
            };
        }
    }
    return band(bounds.slots);
}

fn accessible_label(view: View, bounds: Bounds, buffer: *[256]u8) []const u8 {
    if (bounds.empty()) {
        return std.mem.print(buffer, "{t} chart: {d} series; No data", .{
            view.kind, view.count(),
        }) catch unreachable;
    }
    return std.mem.print(buffer, "{t} chart: {d} series; x {e} to {e}; y {e} to {e}", .{
        view.kind, view.count(), bounds.x.start, bounds.x.end, bounds.value.start, bounds.value.end,
    }) catch unreachable;
}

fn draw_marks(
    canvas: Canvas,
    view: View,
    bounds: Bounds,
    drawing: Drawing,
    options: Options,
    cursor: ?Point,
) DrawError!void {
    const area = drawing.geometry.area;
    try canvas.clip_push(area);
    defer canvas.clip_pop();
    try drawing.geometry.grid(canvas);
    switch (view.kind) {
        .line, .area, .bar, .scatter, .sparkline => {
            try draw_series(canvas, view, bounds, drawing.mapping, options);
        },
        .pie, .donut => try draw_radial(canvas, area, view, drawing.buckets, options),
        .histogram => try draw_histogram(canvas, view, drawing.mapping),
        .heatmap => {
            const heat = view.heat.?;
            try canvas.draw_rect(area, .{ .fill = heat.low });
            try heat_tiles(canvas, heat, bounds.value, area, 0);
            if (heat.values.len > HEAT_BATCH) return;
        },
    }
    if (cursor) |point| try crosshair(canvas, area, point);
}

const Mark = struct { point: Point, base: Point, index: u16 };

fn draw_series(
    canvas: Canvas,
    view: View,
    bounds: Bounds,
    mapping: Mapping,
    options: Options,
) DrawError!void {
    const radius = mark_radius(canvas.ctx);
    const smooth = options.smooth and (view.kind == .line or view.kind == .sparkline);
    // Circles use at most 11 raster points at the capped radius. Smooth lines emit four
    // samples per segment; an area's lower edge takes the same space as its top edge.
    const per_mark: usize = switch (view.kind) {
        .scatter => switch (options.point_mark) {
            .circle => 11,
            .square => 4,
            .triangle => 3,
        },
        .area => 2,
        .bar => 4,
        .line, .sparkline => if (smooth) 4 else 1,
        else => unreachable,
    };
    const total_budget = if (view.kind == .bar or view.kind == .scatter)
        @min(MARK_OPS_MAX, MARK_POINTS_MAX / per_mark)
    else
        MARK_POINTS_MAX / per_mark;
    const budget = total_budget / bounds.active;
    for (view.series, 0..) |series, s| {
        if (series.y.len == 0) continue;
        var storage: [POINTS_PER_SERIES_MAX]Mark = undefined;
        const marks = storage[0..series.y.len];
        for (marks, 0..) |*mark, i| {
            const x = x_at(series, i);
            const span = try stack_span(view.series, s, i, view.stacked(options));
            mark.* = .{
                .point = try mapping.point(x, span.end),
                .base = if (view.kind == .bar or view.kind == .area)
                    try mapping.point(x, try mapping.base(span.start))
                else
                    undefined,
                .index = @intCast(i),
            };
        }
        const selected = decimate(marks, mapping, budget);
        const color = palette[s];
        switch (view.kind) {
            .line, .sparkline => try draw_line(canvas, selected, color, smooth, radius),
            .area => try draw_area(canvas, selected, color, options.area_alpha, radius),
            .bar => {
                const groups = if (options.stacked) 1 else view.series.len;
                const group = if (options.stacked) 0 else s;
                try draw_bars(canvas, selected, mapping, bounds.slots, groups, group, color);
            },
            .scatter => for (selected) |mark| {
                try draw_point(canvas, mark.point, radius, color, options.point_mark);
            },
            else => unreachable,
        }
    }
}

fn shape_less(horizontal: bool, a: Mark, b: Mark) bool {
    const x = if (horizontal) a.point.y else a.point.x;
    const y = if (horizontal) b.point.y else b.point.x;
    return x < y or (x == y and a.index < b.index);
}

/// Keep the two extrema in each occupied bucket in screen x order. Horizontal bars
/// use the category axis for buckets instead. The index makes equal-x ties stable.
fn decimate(marks: []Mark, mapping: Mapping, budget: usize) []Mark {
    std.debug.assert(marks.len <= POINTS_PER_SERIES_MAX);
    std.debug.assert(budget >= 2);
    if (marks.len <= budget) return marks;
    std.mem.sort(Mark, marks, mapping.horizontal, shape_less);
    const start = if (mapping.horizontal) mapping.box.y else mapping.box.x;
    const span = if (mapping.horizontal) mapping.box.height else mapping.box.width;
    const buckets = @min(@max(1, @ceil(span)), scalar(budget / 2));
    var output: usize = 0;
    var low: usize = 0;
    var high: usize = 0;
    var previous = bucket_of(mapping.category_coord(marks[0].point), start, span, buckets);
    for (1..marks.len + 1) |i| {
        const bucket = if (i < marks.len)
            bucket_of(mapping.category_coord(marks[i].point), start, span, buckets)
        else
            buckets;
        if (bucket == previous) {
            const value = mapping.value_coord(marks[i].point);
            if (value < mapping.value_coord(marks[low].point)) low = i;
            if (value >= mapping.value_coord(marks[high].point)) high = i;
            continue;
        }
        const a = marks[@min(low, high)];
        const b = marks[@max(low, high)];
        marks[output] = a;
        output += 1;
        if (low != high) {
            marks[output] = b;
            output += 1;
        }
        std.debug.assert(output <= i);
        low = i;
        high = i;
        previous = bucket;
    }
    std.debug.assert(output <= budget);
    return marks[0..output];
}

fn bucket_of(x: f32, start: f32, span: f32, buckets: f32) f32 {
    return std.math.clamp(@floor((x - start) / span * buckets), 0, buckets - 1);
}

fn mark_radius(ctx: *const context.Context) f32 {
    return if (ctx.metrics.unit == .cell) 0.42 else std.math.clamp(ctx.metrics.line / 7, 1, 3);
}

fn draw_line(
    canvas: Canvas,
    marks: []const Mark,
    color: ColorToken,
    smooth: bool,
    radius: f32,
) DrawError!void {
    if (marks.len == 1) return canvas.circle(marks[0].point, radius, .{ .fill = color });
    std.debug.assert(marks.len <= POINTS_PER_SERIES_MAX);
    var points: [MARK_POINTS_MAX]Point = undefined;
    var count: u16 = 0;
    for (marks, 0..) |mark, i| {
        if (smooth and i > 0) {
            const prev = marks[i - 1].point;
            for (1..4) |step| {
                const t = scalar(step) / 4;
                // Flatten the tangent at the sample. The curve never overshoots its samples.
                const part = t * t * (3 - 2 * t);
                points[count] = .{
                    .x = prev.x + (mark.point.x - prev.x) * t,
                    .y = prev.y + (mark.point.y - prev.y) * part,
                };
                count += 1;
            }
        }
        points[count] = mark.point;
        count += 1;
    }
    const ink: Canvas.LineOptions = .{ .color = color, .width = plot.stroke_width(canvas.ctx) };
    try canvas.polyline(points[0..count], ink);
}

fn draw_area(
    canvas: Canvas,
    marks: []Mark,
    color: ColorToken,
    alpha: f32,
    radius: f32,
) DrawError!void {
    if (marks.len == 1) {
        const mark = marks[0];
        const box = rect_between(mark.base, .{ .x = mark.point.x + radius, .y = mark.point.y });
        return canvas.draw_rect(.{
            .x = box.x - radius,
            .y = box.y,
            .width = 2 * radius,
            .height = box.height,
        }, .{ .fill = color, .alpha = alpha });
    }
    std.debug.assert(marks.len <= MARK_POINTS_MAX / 2);
    std.mem.sort(Mark, marks, false, shape_less);
    var polygon: [MARK_POINTS_MAX]Point = undefined;
    for (marks, 0..) |mark, i| {
        polygon[i] = mark.point;
        polygon[2 * marks.len - 1 - i] = mark.base;
    }
    try canvas.polygon(polygon[0 .. 2 * marks.len], .{ .fill = color, .alpha = alpha });
}

fn rect_between(a: Point, b: Point) Rect {
    return .{
        .x = @min(a.x, b.x),
        .y = @min(a.y, b.y),
        .width = @abs(a.x - b.x),
        .height = @abs(a.y - b.y),
    };
}

fn draw_bars(
    canvas: Canvas,
    marks: []const Mark,
    mapping: Mapping,
    slots: usize,
    groups: usize,
    group: usize,
    color: ColorToken,
) DrawError!void {
    std.debug.assert(marks.len <= MARK_OPS_MAX);
    for (marks) |mark| {
        try fill_rect(canvas, bar_box(mark, mapping, slots, groups, group), color, 1);
    }
}

fn bar_box(mark: Mark, mapping: Mapping, slots: usize, groups: usize, group: usize) Rect {
    const span = if (mapping.horizontal) mapping.box.height else mapping.box.width;
    const step = 0.8 * span / scalar(slots) / scalar(groups);
    const shift = step * (scalar(group) + 0.5 - scalar(groups) / 2);
    var box = rect_between(mark.base, mark.point);
    if (mapping.horizontal) {
        box.y += shift - step * 0.45;
        box.height = step * 0.9;
    } else {
        box.x += shift - step * 0.45;
        box.width = step * 0.9;
    }
    return box;
}

fn fill_rect(canvas: Canvas, box: Rect, color: ColorToken, alpha: f32) Canvas.Error!void {
    if (box.width <= 0 or box.height <= 0 or alpha <= 0) return;
    const right = box.x + box.width;
    const bottom = box.y + box.height;
    try canvas.polygon(&.{
        .{ .x = box.x, .y = box.y },  .{ .x = right, .y = box.y },
        .{ .x = right, .y = bottom }, .{ .x = box.x, .y = bottom },
    }, .{ .fill = color, .alpha = alpha });
}

fn draw_point(
    canvas: Canvas,
    point: Point,
    r: f32,
    color: ColorToken,
    shape: PointMark,
) DrawError!void {
    switch (shape) {
        .circle => try canvas.circle(point, r, .{ .fill = color }),
        .square => try fill_rect(canvas, .{
            .x = point.x - r,
            .y = point.y - r,
            .width = 2 * r,
            .height = 2 * r,
        }, color, 1),
        .triangle => try canvas.polygon(&.{
            .{ .x = point.x, .y = point.y - r },
            .{ .x = point.x + r, .y = point.y + r },
            .{ .x = point.x - r, .y = point.y + r },
        }, .{ .fill = color }),
    }
}

const Bins = struct {
    edges: [BINS_MAX + 1]f64 = undefined,
    counts: [BINS_MAX]f64 = @splat(0),
    centers: [BINS_MAX]f64 = undefined,
    len: u8 = 0,

    fn init(hist: Histogram) Error!Bins {
        if (hist.values.len > POINTS_PER_SERIES_MAX) return error.TooManyPoints;
        if (hist.edges.len > BINS_MAX + 1) return error.InvalidData;
        if (hist.bins) |n| {
            if (n == 0 or n > BINS_MAX) return error.InvalidData;
        }
        var lo = std.math.inf(f64);
        var hi = -lo;
        for (hist.values) |sample| {
            if (!std.math.isFinite(sample)) return error.InvalidData;
            lo = @min(lo, sample);
            hi = @max(hi, sample);
        }
        var bins: Bins = .{};
        if (hist.edges.len != 0) {
            if (hist.edges.len < 2) return error.InvalidData;
            for (hist.edges, 0..) |edge, i| {
                if (!std.math.isFinite(edge)) return error.InvalidData;
                if (i != 0 and edge <= hist.edges[i - 1]) return error.InvalidData;
                bins.edges[i] = edge;
            }
            bins.len = @intCast(hist.edges.len - 1);
        } else if (hist.values.len != 0) {
            if (lo == hi) {
                const pad = @max(0.5, @abs(lo) * 0.01);
                bins.edges[0] = saturate(@as(f128, lo) - pad);
                bins.edges[1] = saturate(@as(f128, hi) + pad);
                bins.len = 1;
            } else {
                bins.len = hist.bins orelse @intFromFloat(@ceil(@sqrt(number(hist.values.len))));
                const scale: plot.Scale = .{ .linear = .{ .start = lo, .end = hi } };
                const range: plot.Span = .{ .start = 0, .end = number(bins.len) };
                var unique: u8 = 0;
                for (0..@as(usize, bins.len) + 1) |i| {
                    const edge = try scale.inverse(number(i), range);
                    if (unique != 0 and edge == bins.edges[unique - 1]) continue;
                    bins.edges[unique] = edge;
                    unique += 1;
                }
                bins.len = unique - 1;
            }
        }
        if (bins.len == 0) return bins;
        for (0..bins.len) |i| {
            bins.centers[i] = @floatCast((@as(f128, bins.edges[i]) + bins.edges[i + 1]) / 2);
        }
        for (hist.values) |sample| {
            if (sample < bins.edges[0] or sample > bins.edges[bins.len]) continue;
            for (0..bins.len) |i| {
                if (sample < bins.edges[i + 1] or i + 1 == bins.len) {
                    bins.counts[i] += 1;
                    break;
                }
            }
        }
        return bins;
    }
};

fn draw_histogram(canvas: Canvas, view: View, mapping: Mapping) DrawError!void {
    const counts = view.series[0].y;
    std.debug.assert(counts.len <= BINS_MAX);
    for (counts, 0..) |count, i| {
        const left = try mapping.point(view.histogram_edges[i], try mapping.base(0));
        const right = try mapping.point(view.histogram_edges[i + 1], count);
        try fill_rect(canvas, rect_between(left, right), palette[0], 1);
    }
}

const Radial = struct {
    spans: [PIE_SLICES_MAX]plot.Span = undefined,
    values: [PIE_SLICES_MAX]f64 = undefined,
    len: u8 = 0,

    fn init(values: []const f64) Radial {
        std.debug.assert(values.len <= POINTS_PER_SERIES_MAX);
        var result: Radial = .{ .len = @intCast(@min(values.len, PIE_SLICES_MAX)) };
        var total: f128 = 0;
        for (values) |value| total += value;
        std.debug.assert(total > 0);
        var angle: f128 = 0;
        for (0..result.len) |index| {
            var value: f128 = values[index];
            if (index + 1 == result.len) {
                for (values[index + 1 ..]) |rest| value += rest;
            }
            const end = angle + value / total * std.math.tau;
            result.spans[index] = .{ .start = @floatCast(angle), .end = @floatCast(end) };
            result.values[index] = saturate(value);
            angle = end;
        }
        return result;
    }
};

fn radial_point(area: Rect, distance: f32, angle: f32) Point {
    const center = area.center();
    const radius = @min(area.width, area.height) / 2 * distance;
    return .{ .x = center.x + radius * @sin(angle), .y = center.y - radius * @cos(angle) };
}

fn slice_name(view: View, options: Options, index: usize) []const u8 {
    const series = view.series[0];
    if (index + 1 == PIE_SLICES_MAX and series.y.len > PIE_SLICES_MAX) return "Other";
    if (options.x_scale) |scale| {
        if (scale == .category) {
            const x = x_at(series, index);
            if (x >= 0 and x < number(scale.category.len) and @trunc(x) == x) {
                return scale.category[@intFromFloat(x)];
            }
        }
    }
    return "";
}

fn draw_radial(
    canvas: Canvas,
    area: Rect,
    view: View,
    radial: Radial,
    options: Options,
) DrawError!void {
    const inner: f32 = if (view.kind == .donut) 0.52 else 0;
    for (radial.spans[0..radial.len], 0..) |span, i| {
        const angle: f32 = @floatCast(span.end - span.start);
        if (angle <= 0) continue;
        const start: f32 = @floatCast(span.start);
        const middle = start + angle / 2;
        const steps: usize = @intFromFloat(@max(2, @ceil(angle / std.math.tau * 32)));
        var points: [2 * (32 + 1)]Point = undefined;
        const count = steps + 1;
        for (0..count) |j| {
            const a = start + angle * scalar(j) / scalar(steps);
            points[j] = radial_point(area, 1, a);
            points[2 * count - j - 1] = radial_point(area, inner, a);
        }
        if (inner == 0) points[count] = area.center();
        try canvas.polygon(points[0..if (inner == 0) count + 1 else 2 * count], .{
            .fill = palette[i % SERIES_MAX],
        });
        if (angle < options.slice_label_angle) continue;
        const anchor = radial_point(area, (1 + inner) / 2, middle);
        const width = 2 * @min(anchor.x - area.x, area.x + area.width - anchor.x);
        var label_buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
        const name = slice_name(view, options, i);
        const value = try plot.number_label(radial.values[i], &label_buffer);
        const label = if (name.len != 0) name else value;
        const fit = plot.fit_text(canvas.ctx, .small, label, width);
        try canvas.text(anchor, fit, .{
            .role = .small,
            .color = .strong,
            .anchor = .middle,
            .baseline = .middle,
        });
    }
}

fn tile_box(heat: Heatmap, area: Rect, index: usize) Rect {
    const w = area.width / scalar(heat.columns);
    const h = area.height / scalar(heat.rows);
    return .{
        .x = area.x + w * scalar(index % heat.columns),
        .y = area.y + h * scalar(heat.rows - 1 - index / heat.columns),
        .width = w,
        .height = h,
    };
}

fn heat_tiles(
    canvas: Canvas,
    heat: Heatmap,
    span: plot.Span,
    area: Rect,
    batch: usize,
) DrawError!void {
    const start = batch * HEAT_BATCH;
    const end = @min(heat.values.len, start + HEAT_BATCH);
    const scale: plot.Scale = .{ .linear = span };
    for (heat.values[start..end], start..) |value, i| {
        // The low token is one opaque backing. The high token composites over it once per tile.
        const part: f32 = @floatCast(try scale.unit_part(value));
        try fill_rect(canvas, tile_box(heat, area, i), heat.high, part);
    }
}

// A 64 by 64 heatmap exceeds the op limit of a single canvas. Each batch paints in an
// attached, paint-only layer of the same size; it adds no layout space or tab stop.
fn heat_layer(
    ctx: *context.Context,
    screen: Rect,
    heat: Heatmap,
    span: plot.Span,
    area: Rect,
    batch: usize,
    cursor: ?Point,
) DrawError!void {
    const wrapper = try ctx.make_id(@src(), .{ .number = batch });
    var decl = element.box_declaration(ctx, .{
        .width = .{ .fixed = screen.width },
        .height = .{ .fixed = screen.height },
    });
    decl.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .pointer_capture_mode = .passthrough,
        .z_index = ctx.layer.z(),
    };
    try ctx.open(wrapper, decl, .{});
    defer ctx.close();
    const canvas = try Canvas.canvas_begin(ctx, @src(), .{});
    defer Canvas.canvas_end(ctx);
    _ = canvas.rect() orelse return;
    try canvas.clip_push(area);
    defer canvas.clip_pop();
    try heat_tiles(canvas, heat, span, area, batch);
    if (cursor) |point| try crosshair(canvas, area, point);
}
const HoverState = struct {
    picked: ?Hit = null,
    keyboard: bool = false,
    pointer: ?Point = null,
};

fn interact(
    canvas: Canvas,
    src: std.lang.SourceLocation,
    hit: element.Interaction,
    view: View,
    drawing: Drawing,
    options: Options,
) DrawError!struct { ?Hit, ?Point } {
    if (options.disabled) return .{ null, null };
    const ctx = canvas.ctx;
    const area = drawing.geometry.area;
    const target = hit.target orelse return .{ null, null };
    const at: Point = .{ .x = ctx.pointer.x - target.box.x, .y = ctx.pointer.y - target.box.y };
    const state = try ctx.state(HoverState, canvas.id, 0, .{});
    const moved = state.pointer == null or !std.meta.eql(state.pointer.?, ctx.pointer);
    if (moved) state.keyboard = false;
    state.pointer = ctx.pointer;
    if (!hit.focused) state.keyboard = false;
    if (state.picked) |picked| {
        if (picked.series >= view.count() or picked.point >= view.point_count(picked.series)) {
            state.picked = null;
        }
    }
    if (!state.keyboard) {
        state.picked = if (hit.hovered and area.contains(at))
            try nearest(view, drawing, options, at)
        else
            null;
    }
    if (hit.focused) {
        const events = ctx.frame_events();
        std.debug.assert(events.len <= ctx.options.events_max);
        for (events) |*event| {
            if (event.handled or event.data != .key) continue;
            if (!event.data.key.mods.is_none()) continue;
            const right = switch (event.data.key.code) {
                .left => false,
                .right => true,
                else => continue,
            };
            state.picked = next_point(view, drawing.buckets, state.picked, right);
            state.keyboard = true;
            ctx.handle(event, src);
        }
    }
    const picked = state.picked orelse return .{ null, null };
    const cursor = try point_position(view, drawing, options, picked);
    try hover_tip(canvas, view, drawing, options, picked, cursor, hit.hovered, state.keyboard);
    return .{ picked, cursor };
}

fn point_position(view: View, drawing: Drawing, options: Options, picked: Hit) Error!Point {
    const area = drawing.geometry.area;
    if (view.heat) |heat| return tile_box(heat, area, picked.point).center();
    if (view.radial()) {
        const span = drawing.buckets.spans[picked.point];
        const radius: f32 = if (view.kind == .donut) 0.76 else 0.58;
        return radial_point(area, radius, @floatCast((span.start + span.end) / 2));
    }
    const series = view.series[picked.series];
    const x = x_at(series, picked.point);
    const span = try stack_span(view.series, picked.series, picked.point, view.stacked(options));
    const point = try drawing.mapping.point(x, span.end);
    if (view.kind != .bar or options.stacked) return point;
    const groups = view.series.len;
    var slots: usize = 1;
    for (view.series) |item| slots = @max(slots, item.y.len);
    const mark: Mark = .{ .point = point, .base = point, .index = picked.point };
    const center = bar_box(mark, drawing.mapping, slots, groups, picked.series).center();
    return if (drawing.mapping.horizontal)
        .{ .x = point.x, .y = center.y }
    else
        .{ .x = center.x, .y = point.y };
}

fn nearest(view: View, drawing: Drawing, options: Options, at: Point) Error!?Hit {
    const area = drawing.geometry.area;
    if (view.heat) |heat| {
        const col = @min(heat.columns - 1, @as(u16, @intFromFloat(
            (at.x - area.x) / area.width * scalar(heat.columns),
        )));
        const top_row = @min(heat.rows - 1, @as(u16, @intFromFloat(
            (at.y - area.y) / area.height * scalar(heat.rows),
        )));
        const row: u16 = heat.rows - 1 - top_row;
        return .{ .series = 0, .point = row * heat.columns + col };
    }
    if (view.radial()) {
        const center = area.center();
        const dx = at.x - center.x;
        const dy = at.y - center.y;
        const radius = @min(area.width, area.height) / 2;
        const distance = @sqrt(dx * dx + dy * dy);
        if (distance > radius or (view.kind == .donut and distance < radius * 0.52)) return null;
        const angle = @mod(std.math.atan2(@as(f64, dx), @as(f64, -dy)), std.math.tau);
        for (drawing.buckets.spans[0..drawing.buckets.len], 0..) |span, i| {
            if (angle >= span.start and angle < span.end) {
                return .{ .series = 0, .point = @intCast(i) };
            }
        }
        return null;
    }
    var best: ?Hit = null;
    var dx = std.math.inf(f32);
    var dy = dx;
    for (0..view.count()) |s| {
        for (0..view.point_count(s)) |i| {
            const candidate: Hit = .{ .series = @intCast(s), .point = @intCast(i) };
            const p = try point_position(view, drawing, options, candidate);
            const x = @abs(p.x - at.x);
            const y = @abs(p.y - at.y);
            if (x < dx or (x == dx and y < dy)) {
                best = candidate;
                dx = x;
                dy = y;
            }
        }
    }
    return best;
}

fn point_order(view: View, hit: Hit) f64 {
    if (view.heat != null or view.radial()) return number(hit.point);
    return x_at(view.series[hit.series], hit.point);
}

fn order_less(view: View, a: Hit, b: Hit) bool {
    const x = point_order(view, a);
    const y = point_order(view, b);
    return x < y or (x == y and a.point < b.point);
}

fn next_point(view: View, radial: Radial, picked: ?Hit, right: bool) ?Hit {
    // Keep the current series; otherwise start at the first non-empty series.
    for (0..view.count()) |s| {
        if (picked) |current| {
            if (s != current.series) continue;
        }
        var best: ?Hit = null;
        for (0..view.point_count(s)) |i| {
            if (view.radial() and radial.spans[i].start == radial.spans[i].end) continue;
            const hit: Hit = .{ .series = @intCast(s), .point = @intCast(i) };
            if (picked) |current| {
                if (right and !order_less(view, current, hit)) continue;
                if (!right and !order_less(view, hit, current)) continue;
            }
            if (best) |old| {
                if (right and !order_less(view, hit, old)) continue;
                if (!right and !order_less(view, old, hit)) continue;
            }
            best = hit;
        }
        if (best != null) return best;
    }
    return picked;
}

fn hover_tip(
    canvas: Canvas,
    view: View,
    drawing: Drawing,
    options: Options,
    hit: Hit,
    cursor: Point,
    hovered: bool,
    keyboard: bool,
) DrawError!void {
    const ctx = canvas.ctx;
    const screen = canvas.rect().?;
    var name: []const u8 = "Series";
    var value: f64 = undefined;
    if (view.heat) |heat| {
        name = "Heatmap";
        value = heat.values[hit.point];
    } else {
        const series = view.series[hit.series];
        if (series.name.len != 0) name = series.name;
        value = series.y[hit.point];
        if (view.radial()) {
            const slice = slice_name(view, options, hit.point);
            if (slice.len != 0) name = slice;
            value = drawing.buckets.values[hit.point];
        }
    }
    name = plot.fit_text(ctx, .small, name, screen.width);
    var value_buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
    const text = try plot.number_label(value, &value_buffer);
    var buffer: [2 * plot.LABEL_BYTES_MAX + 8]u8 = undefined;
    const message = std.mem.print(&buffer, "{s}: {s}", .{ name, text }) catch unreachable;
    const anchor: Rect = .{ .x = screen.x + cursor.x, .y = screen.y + cursor.y };
    if (hovered) {
        try tooltip.request(ctx, canvas.id, message, .above);
        if (ctx.tooltip_request) |*request| {
            if (request.owner == canvas.id) request.box = anchor;
        }
    } else if (keyboard) {
        // The passive request helper checks the pointer. Use the same tooltip renderer for a
        // keyboard cursor, anchored to the data point rather than the whole canvas.
        ctx.tooltip_request = .{
            .appearance = .standard,
            .owner = canvas.id,
            .box = anchor,
            .text = try ctx.add_text(message),
            .side = .above,
        };
    }
}

fn crosshair(canvas: Canvas, box: Rect, point: Point) Canvas.Error!void {
    const p: Point = .{
        .x = std.math.clamp(point.x, box.x, box.x + box.width),
        .y = std.math.clamp(point.y, box.y, box.y + box.height),
    };
    const ink: Canvas.LineOptions = .{ .color = .focus, .width = plot.stroke_width(canvas.ctx) };
    try canvas.line(.{ .x = p.x, .y = box.y }, .{ .x = p.x, .y = box.y + box.height }, ink);
    try canvas.line(.{ .x = box.x, .y = p.y }, .{ .x = box.x + box.width, .y = p.y }, ink);
}
