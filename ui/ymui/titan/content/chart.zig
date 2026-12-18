//! Bounded charts drawn on a canvas. Inputs are borrowed for the duration of the call.
const std = @import("std");
const Canvas = @import("ymui").Canvas;
const context = @import("ymui").context;
const element = @import("ymui").element;
const plot = @import("plot.zig");
const command = @import("ymui").command;
const ColorToken = command.ColorToken;
const Rgba = command.Rgba;
const tooltip = @import("../overlays/tooltip.zig");
const Point = Canvas.Point;
const Rect = Canvas.Rect;
const Key = @import("ymui").id.Key;

pub const SERIES_MAX = 8;
pub const POINTS_PER_SERIES_MAX = 2048;
pub const BINS_MAX = 64;
pub const SIDE_MAX = 64;
const PIE_SLICES_MAX = 64;
pub const RADAR_AXES_MAX = 16;
pub const CANDLES_MAX = 128;
pub const SANKEY_NODES_MAX = 32;
pub const SANKEY_LINKS_MAX = 96;
pub const SANKEY_COLUMNS_MAX = 8;
const RIBBON_STEPS = 12;
const HEAT_BATCH = Canvas.OPS_MAX - 96;
const MARK_OPS_MAX = Canvas.OPS_MAX - 96;
const MARK_POINTS_MAX = Canvas.POINTS_MAX - 2 * (2 * plot.TICKS_MAX + 2);
comptime {
    std.debug.assert(plot.LEGEND_MAX == SERIES_MAX);
    std.debug.assert(plot.Stack.SERIES_MAX == SERIES_MAX);
    std.debug.assert(2 * CANDLES_MAX < MARK_OPS_MAX);
    std.debug.assert(SANKEY_LINKS_MAX + 2 * SANKEY_NODES_MAX < MARK_OPS_MAX);
    std.debug.assert(2 * (RIBBON_STEPS + 1) * SANKEY_LINKS_MAX < MARK_POINTS_MAX);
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
    /// Null is an unknown key when the chart has an ordinal color scale.
    category: ?plot.CategoryIndex = null,
    /// Exact RGBA color override for this series (when null, uses theme token palette).
    color_rgba: ?Rgba = null,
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

pub const Radar = struct {
    axes: []const []const u8,
    /// Each series has one y value in [0, maximum] per axis. Leave x empty.
    series: []const Series,
    maximum: f64 = 1,
};

pub const Candle = struct {
    x: f64,
    open: f64,
    high: f64,
    low: f64,
    close: f64,
};

pub const Sankey = struct {
    pub const NodeIndex = enum(u8) { _ };
    pub const Node = struct { name: []const u8, column: u8 };
    pub const Link = struct { source: NodeIndex, target: NodeIndex, value: f64 };

    /// Every node has a link. Nodes stack in input order in columns starting at zero.
    nodes: []const Node,
    /// Positive links from one column to the next. Links stack in input order at each node.
    links: []const Link,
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
    radar: Radar,
    /// Candle x values must be strictly increasing.
    candlestick: []const Candle,
    sankey: Sankey,
};

pub const PointMark = enum { circle, square, triangle };
pub const Orientation = enum { vertical, horizontal };
pub const LegendMode = enum { auto, show, hide };
pub const TickFormat = enum { number, usd, compact };
pub const GridLines = enum { both, horizontal, none };
pub const CrosshairMode = enum { both, vertical, none };
pub const TooltipMode = enum { point, column_card };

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
    x_ticks: u8 = 6,
    y_ticks: u8 = 6,
    y_tick_format: TickFormat = .number,
    grid_lines: GridLines = .both,
    legend: LegendMode = .auto,
    /// Styles line, area, bar, scatter, sparkline, and radar series and their legend.
    series_colors: ?plot.Ordinal(ColorToken) = null,
    disabled: bool = false,
    tab_index: u16 = 0,
    smooth: bool = false,
    /// Stacks share x positions. Positive and negative values use separate stacks.
    stacked: bool = false,
    area_alpha: f32 = 0.32,
    area_stroke: bool = false,
    stroke_width: ?f32 = null,
    crosshair_mode: CrosshairMode = .both,
    tooltip_mode: TooltipMode = .point,
    /// Optional per-index header labels for `.column_card` hover tooltips.
    x_tooltip_labels: []const []const u8 = &.{},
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
    /// Radar points index axes. Candles use series 0. Sankey uses series 0 for links and
    /// series 1 for nodes. All indices refer to the supplied data, not the rendered order.
    hovered: ?Hit = null,
};

const Kind = std.meta.Tag(Data);
const View = struct {
    kind: Kind,
    series: []const Series = &.{},
    histogram_edges: []const f64 = &.{},
    heat: ?Heatmap = null,
    radar: ?Radar = null,
    candles: []const Candle = &.{},
    sankey: ?Sankey = null,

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
        if (view.heat != null or view.kind == .candlestick) return 1;
        if (view.sankey != null) return 2;
        return view.series.len;
    }

    fn point_count(view: View, series: usize) usize {
        if (view.heat) |heat| return heat.values.len;
        if (view.kind == .candlestick) return view.candles.len;
        if (view.sankey) |flow| return if (series == 0) flow.links.len else flow.nodes.len;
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
    if (view.radar) |radar| return radar_bounds(radar);
    if (view.kind == .candlestick) return candle_bounds(view.candles, options);
    if (view.sankey) |flow| return (try FlowStats.init(flow)).bounds;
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
    var stack: plot.Stack = .{ .mode = .diverging };
    const x = x_at(series[s], i);
    std.debug.assert(s < SERIES_MAX);
    for (series[0..s]) |previous| {
        if (i >= previous.y.len) continue;
        if (x_at(previous, i) != x) return error.InvalidData;
        _ = try stack.push(previous.y[i]);
    }
    return try stack.push(value);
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
        .radar => |radar| {
            view.radar = radar;
            view.series = radar.series;
        },
        .candlestick => |candles| view.candles = candles,
        .sankey => |flow| view.sankey = flow,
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

const CustomTick = struct {
    part: f32 = 0,
    bytes: [plot.LABEL_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    fn text(tick: *const CustomTick) []const u8 {
        return tick.bytes[0..tick.len];
    }
};

const CustomYTicks = struct {
    items: [plot.TICKS_MAX]CustomTick = undefined,
    len: u8 = 0,
    width: f32 = 0,
};

const Drawing = struct {
    mapping: Mapping,
    layout_options: plot.LayoutOptions,
    geometry: plot.Layout,
    custom_y: CustomYTicks = .{},
    buckets: Radial,
    flow: FlowLayout = .{},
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
        result.hovered, cursor = try interact(canvas, src, interaction, view, &drawing, options);
        try draw_marks(canvas, view, bounds, &drawing, options, result.hovered, cursor);
        try drawing.geometry.labels(canvas, drawing.layout_options);
        if (drawing.custom_y.len > 0) try draw_custom_y_labels(canvas, &drawing);
        if (options.tooltip_mode == .column_card) {
            if (result.hovered) |picked| {
                if (cursor) |pt| {
                    try draw_column_card(canvas, local, view, &drawing, options, picked, pt);
                }
            }
        }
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
    const axes = options.axes and !inline_plot and !view.radial() and !bounds.empty() and
        view.radar == null and view.sankey == null;
    var x: plot.Scale = options.x_scale orelse .{ .linear = default_x(view, bounds) };
    var y: plot.Scale = options.y_scale orelse .{ .linear = bounds.y };
    if (horizontal) std.mem.swap(plot.Scale, &x, &y);
    var count: u8 = 0;
    const colors = switch (view.kind) {
        .line, .area, .bar, .scatter, .sparkline, .radar => options.series_colors,
        .pie, .donut, .histogram, .heatmap, .candlestick, .sankey => null,
    };
    if (legend and !inline_plot) {
        for (view.series, 0..) |series, s| {
            if (series.name.len == 0 or series.y.len == 0) continue;
            entries[count] = .{ .name = series.name, .color = series_color(series, s, colors) };
            count += 1;
        }
    }
    const use_custom_y = axes and !horizontal and options.y_tick_format != .number;
    const x_tick_count = if (horizontal) options.y_ticks else options.x_ticks;
    const y_tick_count = if (horizontal) options.x_ticks else options.y_ticks;
    const gap = ctx.metrics.gap(.sm);
    var custom_y: CustomYTicks = .{};
    var plot_box = box;
    if (use_custom_y) {
        custom_y = try measure_custom_y(
            ctx,
            y,
            y_tick_count,
            options.y_tick_format,
            @max(0, box.width / 3 - gap),
        );
        if (custom_y.width > 0) {
            plot_box.x += custom_y.width;
            plot_box.width = @max(0, plot_box.width - custom_y.width);
        }
    }
    const layout_options: plot.LayoutOptions = .{
        .title = if (inline_plot) "" else options.title,
        .x = if (axes) .{
            .scale = x,
            .name = if (horizontal) options.y_label else options.x_label,
            .ticks = x_tick_count,
        } else null,
        .y = if (axes and !use_custom_y) .{
            .scale = y,
            .name = if (horizontal) options.x_label else options.y_label,
            .ticks = y_tick_count,
        } else null,
        .legend = entries[0..count],
    };
    const geometry = try plot.axis_layout(ctx, plot_box, layout_options);
    return .{
        .mapping = .{ .box = geometry.area, .x = x, .y = y, .horizontal = horizontal },
        .layout_options = layout_options,
        .geometry = geometry,
        .custom_y = custom_y,
        .buckets = if (view.radial() and !bounds.empty()) Radial.init(view.series[0].y) else .{},
        .flow = if (view.sankey) |flow| try FlowLayout.init(flow, geometry.area) else .{},
    };
}

fn default_x(view: View, bounds: Bounds) plot.Span {
    if (view.kind == .candlestick) {
        if (view.candles.len < 2) return bounds.x;
        const span = @as(f128, bounds.x.end) - bounds.x.start;
        const margin = span / (2 * number(view.candles.len - 1));
        return .{
            .start = saturate(@as(f128, bounds.x.start) - margin),
            .end = saturate(@as(f128, bounds.x.end) + margin),
        };
    }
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
    if (view.sankey) |flow| {
        return std.mem.print(buffer, "sankey chart: {d} nodes; {d} links", .{
            flow.nodes.len, flow.links.len,
        }) catch unreachable;
    }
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
    drawing: *const Drawing,
    options: Options,
    picked: ?Hit,
    cursor: ?Point,
) DrawError!void {
    const area = drawing.geometry.area;
    try canvas.clip_push(area);
    defer canvas.clip_pop();
    try draw_grid(canvas, drawing, options.grid_lines);
    switch (view.kind) {
        .line, .area, .bar, .scatter, .sparkline => {
            try draw_series(canvas, view, bounds, drawing.mapping, options);
        },
        .pie, .donut => try draw_radial(canvas, area, view, drawing.buckets, options),
        .histogram => try draw_histogram(canvas, view, drawing.mapping),
        .radar => try draw_radar(canvas, area, view.radar.?, options),
        .candlestick => try draw_candles(canvas, view.candles, drawing.mapping),
        .sankey => try draw_flow(canvas, view.sankey.?, &drawing.flow),
        .heatmap => {
            const heat = view.heat.?;
            try canvas.draw_rect(area, .{ .fill = heat.low });
            try heat_tiles(canvas, heat, bounds.value, area, 0);
            if (heat.values.len > HEAT_BATCH) return;
        },
    }
    if (cursor) |point| {
        switch (options.crosshair_mode) {
            .both => try crosshair(canvas, area, point),
            .vertical => try vertical_guide(canvas, view, drawing, options, picked, point),
            .none => {},
        }
    }
}

fn series_color(series: Series, index: usize, scale: ?plot.Ordinal(ColorToken)) ColorToken {
    std.debug.assert(index < SERIES_MAX);
    if (scale) |colors| {
        if (colors.map(series.category)) |color| return color;
    }
    return palette[index];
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
    const smooth = options.smooth and
        (view.kind == .line or view.kind == .area or view.kind == .sparkline);
    // Circles use at most 11 raster points at the capped radius. Smooth lines emit four
    // samples per segment; an area's lower edge takes the same space as its top edge.
    const per_mark: usize = switch (view.kind) {
        .scatter => switch (options.point_mark) {
            .circle => 11,
            .square => 4,
            .triangle => 3,
        },
        .area => if (options.area_stroke) (if (smooth) 12 else 3) else (if (smooth) 8 else 2),
        .bar => 4,
        .line, .sparkline => if (smooth) 4 else 1,
        else => unreachable,
    };
    const total_budget = if (view.kind == .bar or view.kind == .scatter)
        @min(MARK_OPS_MAX, MARK_POINTS_MAX / per_mark)
    else
        MARK_POINTS_MAX / per_mark;
    const budget = total_budget / bounds.active;
    const stroke_w = options.stroke_width orelse plot.stroke_width(canvas.ctx);
    const passes: usize = if (view.kind == .area and options.area_stroke) 2 else 1;
    for (0..passes) |pass| {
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
            const color = series_color(series, s, options.series_colors);
            switch (view.kind) {
                .line, .sparkline => try draw_line(
                    canvas,
                    selected,
                    color,
                    series.color_rgba,
                    smooth,
                    radius,
                    stroke_w,
                ),
                .area => try draw_area(
                    canvas,
                    selected,
                    color,
                    series.color_rgba,
                    options.area_alpha,
                    smooth,
                    pass == 0,
                    options.area_stroke and pass == passes - 1,
                    radius,
                    stroke_w,
                ),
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

fn monotone_tangents(marks: []const Mark, comptime use_base: bool, out: []f32) void {
    const n = marks.len;
    if (n == 0) return;
    if (n == 1) {
        out[0] = 0;
        return;
    }
    var slopes: [POINTS_PER_SERIES_MAX]f32 = undefined;
    for (0..n - 1) |i| {
        const p0 = if (use_base) marks[i].base else marks[i].point;
        const p1 = if (use_base) marks[i + 1].base else marks[i + 1].point;
        const dx = p1.x - p0.x;
        slopes[i] = if (@abs(dx) > 1e-6) (p1.y - p0.y) / dx else 0;
    }
    out[0] = slopes[0];
    out[n - 1] = slopes[n - 2];
    for (1..n - 1) |i| {
        if (slopes[i - 1] * slopes[i] <= 0) {
            out[i] = 0;
        } else {
            out[i] = (slopes[i - 1] + slopes[i]) * 0.5;
        }
    }
    // Fritsch-Carlson monotonicity limiter prevents any overshoot between samples.
    for (0..n - 1) |i| {
        const d = slopes[i];
        if (@abs(d) <= 1e-6) {
            out[i] = 0;
            out[i + 1] = 0;
            continue;
        }
        const a = out[i] / d;
        const b = out[i + 1] / d;
        const sq = a * a + b * b;
        if (sq > 9.0) {
            const factor = 3.0 / @sqrt(sq);
            out[i] = factor * a * d;
            out[i + 1] = factor * b * d;
        }
    }
}

fn hermite_y(y0: f32, y1: f32, m0: f32, m1: f32, dx: f32, t: f32) f32 {
    const t2 = t * t;
    const t3 = t2 * t;
    const h00 = 2 * t3 - 3 * t2 + 1;
    const h10 = t3 - 2 * t2 + t;
    const h01 = -2 * t3 + 3 * t2;
    const h11 = t3 - t2;
    return h00 * y0 + h10 * dx * m0 + h01 * y1 + h11 * dx * m1;
}

fn draw_line(
    canvas: Canvas,
    marks: []const Mark,
    color: ColorToken,
    color_rgba: ?Rgba,
    smooth: bool,
    radius: f32,
    stroke_w: f32,
) DrawError!void {
    if (marks.len == 1) {
        return canvas.circle(marks[0].point, radius, .{ .fill = color, .fill_rgba = color_rgba });
    }
    std.debug.assert(marks.len <= POINTS_PER_SERIES_MAX);
    var tangents: [POINTS_PER_SERIES_MAX]f32 = undefined;
    if (smooth) monotone_tangents(marks, false, tangents[0..marks.len]);
    var points: [MARK_POINTS_MAX]Point = undefined;
    var count: u16 = 0;
    for (marks, 0..) |mark, i| {
        if (smooth and i > 0) {
            const prev = marks[i - 1].point;
            const dx = mark.point.x - prev.x;
            for (1..4) |step| {
                const t = scalar(step) / 4;
                points[count] = .{
                    .x = prev.x + dx * t,
                    .y = hermite_y(prev.y, mark.point.y, tangents[i - 1], tangents[i], dx, t),
                };
                count += 1;
            }
        }
        points[count] = mark.point;
        count += 1;
    }
    const ink: Canvas.LineOptions = .{
        .color = color,
        .color_rgba = color_rgba,
        .width = stroke_w,
    };
    try canvas.polyline(points[0..count], ink);
}

fn draw_area(
    canvas: Canvas,
    marks: []Mark,
    color: ColorToken,
    color_rgba: ?Rgba,
    alpha: f32,
    smooth: bool,
    draw_fill: bool,
    draw_stroke: bool,
    radius: f32,
    stroke_w: f32,
) DrawError!void {
    if (marks.len == 1) {
        const mark = marks[0];
        if (draw_fill) {
            try canvas.circle(mark.point, radius * 2.0, .{
                .fill = color,
                .fill_rgba = color_rgba,
                .alpha = alpha,
            });
        }
        if (draw_stroke) {
            try canvas.circle(mark.point, radius, .{ .fill = color, .fill_rgba = color_rgba });
        }
        return;
    }
    std.mem.sort(Mark, marks, false, shape_less);
    const edge_count: usize = if (smooth) 4 * marks.len - 3 else marks.len;
    std.debug.assert(edge_count * 2 <= MARK_POINTS_MAX);
    var tangents: [POINTS_PER_SERIES_MAX]f32 = undefined;
    var base_tangents: [POINTS_PER_SERIES_MAX]f32 = undefined;
    if (smooth) {
        monotone_tangents(marks, false, tangents[0..marks.len]);
        monotone_tangents(marks, true, base_tangents[0..marks.len]);
    }
    var polygon: [MARK_POINTS_MAX]Point = undefined;
    var count: usize = 0;
    for (marks, 0..) |mark, i| {
        if (smooth and i > 0) {
            const prev = marks[i - 1];
            const dx = mark.point.x - prev.point.x;
            const base_dx = mark.base.x - prev.base.x;
            const non_negative = prev.point.y <= prev.base.y and mark.point.y <= mark.base.y;
            const non_positive = prev.point.y >= prev.base.y and mark.point.y >= mark.base.y;
            for (1..4) |step| {
                const t = scalar(step) / 4;
                const base_point: Point = .{
                    .x = prev.base.x + base_dx * t,
                    .y = hermite_y(
                        prev.base.y,
                        mark.base.y,
                        base_tangents[i - 1],
                        base_tangents[i],
                        base_dx,
                        t,
                    ),
                };
                var top_y = hermite_y(
                    prev.point.y,
                    mark.point.y,
                    tangents[i - 1],
                    tangents[i],
                    dx,
                    t,
                );
                if (non_negative) top_y = @min(top_y, base_point.y);
                if (non_positive) top_y = @max(top_y, base_point.y);
                polygon[count] = .{
                    .x = prev.point.x + dx * t,
                    .y = top_y,
                };
                polygon[2 * edge_count - 1 - count] = base_point;
                count += 1;
            }
        }
        polygon[count] = mark.point;
        polygon[2 * edge_count - 1 - count] = mark.base;
        count += 1;
    }
    std.debug.assert(count == edge_count);
    if (draw_fill) {
        try canvas.polygon(polygon[0 .. 2 * edge_count], .{
            .fill = color,
            .fill_rgba = color_rgba,
            .alpha = alpha,
        });
    }
    if (draw_stroke) {
        try canvas.polyline(polygon[0..edge_count], .{
            .color = color,
            .color_rgba = color_rgba,
            .width = stroke_w,
        });
    }
}

fn format_tick_value(
    tick_format: TickFormat,
    value: f64,
    buffer: *[plot.LABEL_BYTES_MAX]u8,
) plot.Error![]const u8 {
    if (!std.math.isFinite(value)) return error.InvalidValue;
    return switch (tick_format) {
        .number => plot.number_label(value, buffer),
        .usd => blk: {
            if (@abs(value) < 1e-9) break :blk "0";
            if (value > 0 and value < 0.005) break :blk "<$0.01";
            if (value < 0) {
                break :blk std.mem.print(buffer, "-${d:.2}", .{-value}) catch error.NoSpaceLeft;
            }
            break :blk std.mem.print(buffer, "${d:.2}", .{value}) catch error.NoSpaceLeft;
        },
        .compact => blk: {
            if (@abs(value) < 1e-9) break :blk "0";
            const mag = @abs(value);
            const sign: []const u8 = if (value < 0) "-" else "";
            if (mag < 1_000) {
                break :blk std.mem.print(buffer, "{s}{d:.0}", .{ sign, mag }) catch
                    error.NoSpaceLeft;
            }
            if (mag < 1_000_000) {
                const k = mag / 1e3;
                if (mag >= 100_000 or @abs(k - @round(k)) < 0.05) {
                    break :blk std.mem.print(buffer, "{s}{d:.0}K", .{ sign, @round(k) }) catch
                        error.NoSpaceLeft;
                }
                break :blk std.mem.print(buffer, "{s}{d:.1}K", .{ sign, k }) catch
                    error.NoSpaceLeft;
            }
            if (mag < 1_000_000_000) {
                const m = mag / 1e6;
                if (@abs(m - @round(m)) < 0.05) {
                    break :blk std.mem.print(buffer, "{s}{d:.0}M", .{ sign, @round(m) }) catch
                        error.NoSpaceLeft;
                }
                break :blk std.mem.print(buffer, "{s}{d:.1}M", .{ sign, m }) catch
                    error.NoSpaceLeft;
            }
            const b = mag / 1e9;
            break :blk std.mem.print(buffer, "{s}{d:.1}B", .{ sign, b }) catch error.NoSpaceLeft;
        },
    };
}

fn measure_custom_y(
    ctx: *const context.Context,
    scale: plot.Scale,
    wanted: u8,
    tick_format: TickFormat,
    max_width: f32,
) plot.Error!CustomYTicks {
    var result: CustomYTicks = .{};
    const ticks = try scale.ticks(wanted);
    for (ticks.slice()) |tick| {
        var item: CustomTick = .{ .part = @floatCast(try scale.unit_part(tick)) };
        var raw_buf: [plot.LABEL_BYTES_MAX]u8 = undefined;
        const formatted = try format_tick_value(tick_format, tick, &raw_buf);
        const fit = plot.fit_text(ctx, .small, formatted, max_width);
        @memcpy(item.bytes[0..fit.len], fit);
        item.len = @intCast(fit.len);
        result.width = @max(result.width, ctx.text_size(.small, fit).width);
        result.items[result.len] = item;
        result.len += 1;
    }
    return result;
}

fn draw_grid(canvas: Canvas, drawing: *const Drawing, mode: GridLines) Canvas.Error!void {
    const area = drawing.geometry.area;
    if (area.width <= 0 or area.height <= 0) return;
    switch (mode) {
        .none => return,
        .both => {
            if (drawing.custom_y.len == 0) return drawing.geometry.grid(canvas);
            const dash = @max(drawing.geometry.gap, drawing.geometry.line / 5);
            const ink: Canvas.LineOptions = .{
                .color = .border,
                .width = plot.stroke_width(canvas.ctx),
                .dash = .{ .on = dash, .off = dash },
            };
            const x_end = area.x + area.width;
            const y_end = area.y + area.height;
            for (drawing.custom_y.items[0..drawing.custom_y.len]) |item| {
                const y = area.y + (1 - item.part) * area.height;
                try canvas.line(.{ .x = area.x, .y = y }, .{ .x = x_end, .y = y }, ink);
            }
            for (drawing.geometry.x_labels.items[0..drawing.geometry.x_labels.len]) |label| {
                const x = area.x + label.part * area.width;
                try canvas.line(.{ .x = x, .y = area.y }, .{ .x = x, .y = y_end }, ink);
            }
        },
        .horizontal => {
            const ink: Canvas.LineOptions = .{
                .color = .border_variant,
                .width = plot.stroke_width(canvas.ctx),
            };
            const x_end = area.x + area.width;
            if (drawing.custom_y.len > 0) {
                for (drawing.custom_y.items[0..drawing.custom_y.len]) |item| {
                    const y = area.y + (1 - item.part) * area.height;
                    try canvas.line(.{ .x = area.x, .y = y }, .{ .x = x_end, .y = y }, ink);
                }
            } else {
                for (drawing.geometry.y_labels.items[0..drawing.geometry.y_labels.len]) |label| {
                    const y = area.y + (1 - label.part) * area.height;
                    try canvas.line(.{ .x = area.x, .y = y }, .{ .x = x_end, .y = y }, ink);
                }
            }
        },
    }
}

fn custom_tick_less(_: void, a: CustomTick, b: CustomTick) bool {
    return a.part < b.part;
}

fn draw_custom_y_labels(canvas: Canvas, drawing: *const Drawing) Canvas.Error!void {
    const area = drawing.geometry.area;
    if (area.width <= 0 or area.height <= 0) return;
    const bottom = area.y + area.height;
    const line = drawing.geometry.line;
    var previous_y = bottom + line;
    var labels = drawing.custom_y;
    std.mem.sort(CustomTick, labels.items[0..labels.len], {}, custom_tick_less);
    for (labels.items[0..labels.len]) |item| {
        if (item.len == 0) continue;
        const centered = bottom - item.part * area.height - line / 2;
        const y = std.math.clamp(centered, area.y, @max(area.y, bottom - line));
        if (y + line > previous_y) continue;
        previous_y = y;
        try canvas.text(.{ .x = area.x - drawing.geometry.gap, .y = y }, item.text(), .{
            .role = .small,
            .color = .muted,
            .anchor = .end,
        });
    }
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
        const radius = @min(area.width, area.height) / 2;
        const arc: plot.Arc = .{
            .center = area.center(),
            .outer_radius = radius,
            .inner_radius = radius * inner,
            .start = start,
            .sweep = angle,
        };
        try arc.draw(canvas, .{ .fill = palette[i % SERIES_MAX] });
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
fn radar_bounds(radar: Radar) Error!Bounds {
    if (radar.axes.len > RADAR_AXES_MAX) return error.TooManyPoints;
    if (radar.series.len > SERIES_MAX) return error.TooManySeries;
    if (!std.math.isFinite(radar.maximum) or radar.maximum <= 0) return error.InvalidData;
    if (radar.axes.len < 3 and radar.series.len != 0) return error.InvalidData;
    var bounds: Bounds = .{};
    for (radar.series) |series| {
        if (series.x.len != 0 or series.y.len != radar.axes.len) return error.InvalidData;
        for (series.y) |value| {
            if (!(value >= 0 and value <= radar.maximum)) return error.InvalidData;
            include(&bounds.value, value);
        }
        bounds.active += 1;
    }
    if (bounds.active > 0) {
        bounds.x = band(radar.axes.len);
        bounds.y = .{ .start = 0, .end = radar.maximum };
    }
    return bounds;
}

fn axis_angle(index: usize, count: usize) f32 {
    return std.math.tau * scalar(index) / scalar(count);
}

fn radar_radius(axes: bool) f32 {
    return if (axes) 0.7 else 0.92;
}

fn radar_vertex(radar: Radar, area: Rect, hit: Hit, axes: bool) Point {
    const angle = axis_angle(hit.point, radar.axes.len);
    const fraction: f32 = @floatCast(radar.series[hit.series].y[hit.point] / radar.maximum);
    return radial_point(area, radar_radius(axes) * fraction, angle);
}

fn draw_radar(canvas: Canvas, area: Rect, radar: Radar, options: Options) DrawError!void {
    if (options.axes) try draw_spokes(canvas, area, radar.axes);
    var vertices: [RADAR_AXES_MAX]Point = undefined;
    for (radar.series, 0..) |series, index| {
        for (vertices[0..series.y.len], 0..) |*point, i| {
            point.* = radar_vertex(radar, area, .{
                .series = @intCast(index),
                .point = @intCast(i),
            }, options.axes);
        }
        const color = series_color(series, index, options.series_colors);
        try canvas.polygon(vertices[0..series.y.len], .{
            .fill = color,
            .stroke = color,
            .stroke_width = plot.stroke_width(canvas.ctx),
            .alpha = options.area_alpha,
        });
    }
}

fn draw_spokes(canvas: Canvas, area: Rect, axes: []const []const u8) DrawError!void {
    const ink: Canvas.LineOptions = .{ .color = .border, .width = plot.stroke_width(canvas.ctx) };
    const center = area.center();
    var ring: [RADAR_AXES_MAX + 1]Point = undefined;
    const radius = radar_radius(true);
    for (axes, 0..) |axis, i| {
        const angle = axis_angle(i, axes.len);
        ring[i] = radial_point(area, radius, angle);
        try canvas.line(center, ring[i], ink);
        const anchor = radial_point(area, 0.87, angle);
        const width = 2 * @min(anchor.x - area.x, area.x + area.width - anchor.x);
        try canvas.text(anchor, plot.fit_text(canvas.ctx, .small, axis, width), .{
            .role = .small,
            .color = .muted,
            .anchor = .middle,
            .baseline = .middle,
        });
    }
    ring[axes.len] = ring[0];
    try canvas.polyline(ring[0 .. axes.len + 1], ink);
}

fn radar_hit(radar: Radar, area: Rect, axes: bool, at: Point) ?Hit {
    const radius = @min(area.width, area.height) / 10;
    var best = radius * radius;
    var result: ?Hit = null;
    for (radar.series, 0..) |series, s| {
        for (series.y, 0..) |_, i| {
            const hit: Hit = .{ .series = @intCast(s), .point = @intCast(i) };
            const point = radar_vertex(radar, area, hit, axes);
            const x = at.x - point.x;
            const y = at.y - point.y;
            const distance = x * x + y * y;
            if (distance < best) {
                best = distance;
                result = hit;
            }
        }
    }
    return result;
}

fn candle_bounds(candles: []const Candle, options: Options) Error!Bounds {
    if (candles.len > CANDLES_MAX) return error.TooManyPoints;
    var bounds: Bounds = .{};
    for (candles) |candle| {
        if (!std.math.isFinite(candle.x) or candle.x <= bounds.x.end) return error.InvalidData;
        if (!std.math.isFinite(candle.low) or !std.math.isFinite(candle.high)) {
            return error.InvalidData;
        }
        if (!(candle.open >= candle.low and candle.open <= candle.high)) return error.InvalidData;
        if (!(candle.close >= candle.low and candle.close <= candle.high)) return error.InvalidData;
        if (options.x_scale) |scale| {
            if (scale == .log and candle.x <= 0) return error.InvalidValue;
        }
        if (options.y_scale) |scale| {
            if (scale == .log and candle.low <= 0) return error.InvalidValue;
        }
        include(&bounds.x, candle.x);
        include(&bounds.y, candle.low);
        include(&bounds.y, candle.high);
    }
    bounds.value = bounds.y;
    return bounds;
}

const CandleMark = struct {
    x: f32,
    high: f32,
    low: f32,
    body: Rect,
};

fn candle_mark(candles: []const Candle, i: usize, mapping: Mapping) Error!CandleMark {
    const candle = candles[i];
    const high = try mapping.point(candle.x, candle.high);
    const low = try mapping.point(candle.x, candle.low);
    const open = try mapping.point(candle.x, candle.open);
    const close = try mapping.point(candle.x, candle.close);
    var span = mapping.box.width / scalar(candles.len);
    if (i > 0) {
        const previous = try mapping.point(candles[i - 1].x, candle.high);
        span = @min(span, @abs(high.x - previous.x));
    }
    if (i + 1 < candles.len) {
        const next = try mapping.point(candles[i + 1].x, candle.high);
        span = @min(span, @abs(high.x - next.x));
    }
    return .{
        .x = high.x,
        .high = @min(high.y, low.y),
        .low = @max(high.y, low.y),
        .body = .{
            .x = open.x - span * 0.3,
            .y = @min(open.y, close.y),
            .width = span * 0.6,
            .height = @abs(open.y - close.y),
        },
    };
}

fn draw_candles(canvas: Canvas, candles: []const Candle, mapping: Mapping) DrawError!void {
    const stroke = plot.stroke_width(canvas.ctx);
    for (candles, 0..) |candle, i| {
        const mark = try candle_mark(candles, i, mapping);
        const color: ColorToken = if (candle.close < candle.open) .danger else .success;
        try canvas.line(.{ .x = mark.x, .y = mark.high }, .{ .x = mark.x, .y = mark.low }, .{
            .color = color,
            .width = stroke,
        });
        var body = mark.body;
        // A candle with equal open and close still has a visible body.
        body.height = @max(stroke, body.height);
        try fill_rect(canvas, body, color, 1);
    }
}

fn candle_hit(candles: []const Candle, mapping: Mapping, at: Point) Error!?Hit {
    var result: ?Hit = null;
    var best = std.math.inf(f32);
    for (0..candles.len) |i| {
        const mark = try candle_mark(candles, i, mapping);
        const distance = @abs(at.x - mark.x);
        const width = @max(mark.body.width / 2, mapping.box.width / scalar(candles.len) / 16);
        const inside_body = distance <= width and at.y >= mark.body.y and
            at.y <= mark.body.y + @max(mark.body.height, width / 4);
        const inside_wick = distance <= width / 3 and at.y >= mark.high and at.y <= mark.low;
        if ((inside_body or inside_wick) and distance < best) {
            best = distance;
            result = .{ .series = 0, .point = @intCast(i) };
        }
    }
    return result;
}

fn candle_tip(candle: Candle, buffer: []u8) Error![]const u8 {
    var values: [4][plot.LABEL_BYTES_MAX]u8 = undefined;
    const open = try plot.number_label(candle.open, &values[0]);
    const high = try plot.number_label(candle.high, &values[1]);
    const low = try plot.number_label(candle.low, &values[2]);
    const close = try plot.number_label(candle.close, &values[3]);
    return std.mem.print(buffer, "O {s} H {s} L {s} C {s}", .{ open, high, low, close });
}

const FlowStats = struct {
    incoming: [SANKEY_NODES_MAX]f128 = @splat(0),
    outgoing: [SANKEY_NODES_MAX]f128 = @splat(0),
    columns: u8 = 0,
    bounds: Bounds = .{},

    fn init(flow: Sankey) Error!FlowStats {
        if (flow.nodes.len > SANKEY_NODES_MAX) return error.TooManyPoints;
        if (flow.links.len > SANKEY_LINKS_MAX) return error.TooManyPoints;
        var stats: FlowStats = .{};
        for (flow.nodes) |node| {
            if (node.column >= SANKEY_COLUMNS_MAX) return error.InvalidData;
            stats.columns = @max(stats.columns, node.column + 1);
        }
        for (flow.links) |link| {
            const source = @backingInt(link.source);
            const target = @backingInt(link.target);
            if (source >= flow.nodes.len or target >= flow.nodes.len) return error.InvalidData;
            if (flow.nodes[target].column != flow.nodes[source].column + 1) {
                return error.InvalidData;
            }
            if (!std.math.isFinite(link.value) or link.value <= 0) return error.InvalidData;
            stats.outgoing[source] += link.value;
            stats.incoming[target] += link.value;
            include(&stats.bounds.value, link.value);
        }
        var present: [SANKEY_COLUMNS_MAX]bool = @splat(false);
        for (flow.nodes, 0..) |node, i| {
            if (stats.total(i) <= 0) return error.InvalidData;
            present[node.column] = true;
        }
        for (present[0..stats.columns]) |has_nodes| if (!has_nodes) return error.InvalidData;
        if (flow.links.len > 0) {
            stats.bounds.x = band(stats.columns);
            stats.bounds.y = stats.bounds.value;
        }
        return stats;
    }

    fn total(stats: *const FlowStats, index: usize) f128 {
        return @max(stats.incoming[index], stats.outgoing[index]);
    }
};

const Ribbon = struct {
    left: f32,
    right: f32,
    start_y: f32,
    end_y: f32,
    height: f32,

    fn y(ribbon: Ribbon, fraction: f32) f32 {
        const curve = fraction * fraction * (3 - 2 * fraction);
        return ribbon.start_y + curve * (ribbon.end_y - ribbon.start_y);
    }

    fn center(ribbon: Ribbon) Point {
        return .{ .x = (ribbon.left + ribbon.right) / 2, .y = ribbon.y(0.5) + ribbon.height / 2 };
    }

    fn contains(ribbon: Ribbon, point: Point) bool {
        if (ribbon.height <= 0 or ribbon.left >= ribbon.right) return false;
        if (point.x < ribbon.left or point.x >= ribbon.right) return false;
        const steps = scalar(RIBBON_STEPS);
        const sample = (point.x - ribbon.left) / (ribbon.right - ribbon.left) * steps;
        const index = @min(@floor(sample), steps - 1);
        const first = ribbon.y(index / steps);
        const next = ribbon.y((index + 1) / steps);
        const top = first + (sample - index) * (next - first);
        return point.y >= top and point.y < top + ribbon.height;
    }
};

const FlowLayout = struct {
    nodes: [SANKEY_NODES_MAX]Rect = undefined,
    ribbons: [SANKEY_LINKS_MAX]Ribbon = undefined,
    totals: [SANKEY_NODES_MAX]f64 = undefined,
    step: f32 = 0,

    fn init(flow: Sankey, area: Rect) Error!FlowLayout {
        const stats = try FlowStats.init(flow);
        if (stats.columns == 0) return .{};
        var result: FlowLayout = .{ .step = area.width / scalar(stats.columns) };
        var column_weight: [SANKEY_COLUMNS_MAX]f128 = @splat(0);
        var column_count: [SANKEY_COLUMNS_MAX]u8 = @splat(0);
        var most_nodes: u8 = 0;
        for (flow.nodes, 0..) |node, i| {
            const total = stats.total(i);
            result.totals[i] = saturate(total);
            column_weight[node.column] += total;
            column_count[node.column] += 1;
            most_nodes = @max(most_nodes, column_count[node.column]);
        }
        const gap = area.height / (4 * scalar(most_nodes));
        var unit = std.math.inf(f128);
        const count = stats.columns;
        for (column_weight[0..count], column_count[0..count]) |weight, nodes| {
            const height = area.height - scalar(nodes - 1) * gap;
            unit = @min(unit, @as(f128, height) / weight);
        }
        var top: [SANKEY_COLUMNS_MAX]f32 = undefined;
        for (top[0..count], column_weight[0..count], column_count[0..count]) |*y, weight, nodes| {
            y.* = area.y + (area.height - scaled_flow(unit, weight) - scalar(nodes - 1) * gap) / 2;
        }
        var from: [SANKEY_NODES_MAX]f32 = undefined;
        var to: [SANKEY_NODES_MAX]f32 = undefined;
        for (flow.nodes, 0..) |node, i| {
            const total = stats.total(i);
            const rect: Rect = .{
                .x = area.x + (scalar(node.column) + 0.4) * result.step,
                .y = top[node.column],
                .width = 0.2 * result.step,
                .height = scaled_flow(unit, total),
            };
            result.nodes[i] = rect;
            top[node.column] += rect.height + gap;
            from[i] = rect.y + scaled_flow(unit, total - stats.outgoing[i]) / 2;
            to[i] = rect.y + scaled_flow(unit, total - stats.incoming[i]) / 2;
        }
        for (flow.links, 0..) |link, i| {
            const source = @backingInt(link.source);
            const target = @backingInt(link.target);
            const width = scaled_flow(unit, link.value);
            result.ribbons[i] = .{
                .left = result.nodes[source].x + result.nodes[source].width,
                .right = result.nodes[target].x,
                .start_y = from[source],
                .end_y = to[target],
                .height = width,
            };
            from[source] += width;
            to[target] += width;
        }
        return result;
    }

    fn hit(layout: *const FlowLayout, flow: Sankey, point: Point) ?Hit {
        for (layout.nodes[0..flow.nodes.len], 0..) |node, i| {
            if (node.contains(point)) return .{ .series = 1, .point = @intCast(i) };
        }
        for (0..flow.links.len) |index| {
            const i = flow.links.len - index - 1;
            if (layout.ribbons[i].contains(point)) return .{ .series = 0, .point = @intCast(i) };
        }
        return null;
    }
};

fn scaled_flow(unit: f128, value: f128) f32 {
    return @floatCast(unit * value);
}

fn draw_flow(canvas: Canvas, flow: Sankey, layout: *const FlowLayout) DrawError!void {
    for (flow.links, layout.ribbons[0..flow.links.len]) |link, ribbon| {
        if (ribbon.height <= 0) continue;
        var points: [2 * (RIBBON_STEPS + 1)]Point = undefined;
        for (0..RIBBON_STEPS + 1) |i| {
            const fraction = scalar(i) / scalar(RIBBON_STEPS);
            const x = ribbon.left + fraction * (ribbon.right - ribbon.left);
            const y = ribbon.y(fraction);
            points[i] = .{ .x = x, .y = y };
            points[points.len - i - 1] = .{ .x = x, .y = y + ribbon.height };
        }
        try canvas.polygon(&points, .{
            .fill = palette[@backingInt(link.source) % SERIES_MAX],
            .alpha = 0.48,
        });
    }
    for (flow.nodes, layout.nodes[0..flow.nodes.len], 0..) |node, box, i| {
        try fill_rect(canvas, box, palette[i % SERIES_MAX], 1);
        if (box.height < canvas.ctx.metrics.line) continue;
        const label = plot.fit_text(canvas.ctx, .small, node.name, layout.step * 0.8);
        try canvas.text(box.center(), label, .{
            .role = .small,
            .color = .strong,
            .anchor = .middle,
            .baseline = .middle,
        });
    }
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
    drawing: *const Drawing,
    options: Options,
) DrawError!struct { ?Hit, ?Point } {
    if (options.disabled) return .{ null, null };
    const ctx = canvas.ctx;
    const area = drawing.geometry.area;
    const target = hit.target orelse return .{ null, null };
    const state = try ctx.state(HoverState, canvas.id, 0, .{});
    // A move anywhere ends a keyboard pick; else only the moves over the plot change it.
    const pointer = if (state.keyboard) ctx.pointer_any() else ctx.pointer_tracked(target.box);
    const at: Point = .{ .x = pointer.x - target.box.x, .y = pointer.y - target.box.y };
    const moved = state.pointer == null or !std.meta.eql(state.pointer.?, pointer);
    if (moved) state.keyboard = false;
    state.pointer = pointer;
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

fn point_position(view: View, drawing: *const Drawing, options: Options, picked: Hit) Error!Point {
    const area = drawing.geometry.area;
    if (view.heat) |heat| return tile_box(heat, area, picked.point).center();
    if (view.radar) |radar| return radar_vertex(radar, area, picked, options.axes);
    if (view.kind == .candlestick) {
        const candle = view.candles[picked.point];
        return drawing.mapping.point(candle.x, candle.close);
    }
    if (view.sankey != null) {
        if (picked.series == 1) return drawing.flow.nodes[picked.point].center();
        return drawing.flow.ribbons[picked.point].center();
    }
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

fn nearest(view: View, drawing: *const Drawing, options: Options, at: Point) Error!?Hit {
    const area = drawing.geometry.area;
    if (view.sankey) |flow| return drawing.flow.hit(flow, at);
    if (view.kind == .candlestick) return candle_hit(view.candles, drawing.mapping, at);
    if (view.radar) |radar| return radar_hit(radar, area, options.axes, at);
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
    if (view.kind == .candlestick or view.sankey != null or view.radar != null) {
        return number(hit.point);
    }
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
    drawing: *const Drawing,
    options: Options,
    hit: Hit,
    cursor: Point,
    hovered: bool,
    keyboard: bool,
) DrawError!void {
    if (options.tooltip_mode == .column_card) return;
    const ctx = canvas.ctx;
    const screen = canvas.rect().?;
    if (view.kind == .candlestick) {
        var buffer: [4 * plot.LABEL_BYTES_MAX + 16]u8 = undefined;
        const message = try candle_tip(view.candles[hit.point], &buffer);
        return request_tip(canvas, message, cursor, hovered, keyboard);
    }
    var name: []const u8 = "Series";
    var value: f64 = undefined;
    var flow_name: [2 * plot.LABEL_BYTES_MAX + 8]u8 = undefined;
    if (view.sankey) |flow| {
        if (hit.series == 1) {
            const node = flow.nodes[hit.point];
            name = if (node.name.len > 0) node.name else "Node";
            value = drawing.flow.totals[hit.point];
        } else {
            const link = flow.links[hit.point];
            const from = flow.nodes[@backingInt(link.source)].name;
            const to = flow.nodes[@backingInt(link.target)].name;
            const source = plot.fit_text(ctx, .small, from, screen.width / 2);
            const target = plot.fit_text(ctx, .small, to, screen.width / 2);
            name = std.mem.print(&flow_name, "{s} → {s}", .{ source, target }) catch unreachable;
            value = link.value;
        }
    } else if (view.heat) |heat| {
        name = "Heatmap";
        value = heat.values[hit.point];
    } else {
        const series = view.series[hit.series];
        if (series.name.len != 0) name = series.name;
        value = series.y[hit.point];
        if (view.radar) |radar| {
            const axis = plot.fit_text(ctx, .small, radar.axes[hit.point], screen.width / 2);
            const series_name = plot.fit_text(ctx, .small, name, screen.width / 2);
            name = std.mem.print(&flow_name, "{s} / {s}", .{ series_name, axis }) catch unreachable;
        }
        if (view.radial()) {
            const slice = slice_name(view, options, hit.point);
            if (slice.len != 0) name = slice;
            value = drawing.buckets.values[hit.point];
        }
    }
    name = plot.fit_text(ctx, .small, name, screen.width);
    var value_buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
    const text = try format_tick_value(options.y_tick_format, value, &value_buffer);
    var buffer: [2 * plot.LABEL_BYTES_MAX + 8]u8 = undefined;
    const message = std.mem.print(&buffer, "{s}: {s}", .{ name, text }) catch unreachable;
    try request_tip(canvas, message, cursor, hovered, keyboard);
}

fn request_tip(
    canvas: Canvas,
    message: []const u8,
    cursor: Point,
    hovered: bool,
    keyboard: bool,
) DrawError!void {
    const ctx = canvas.ctx;
    const screen = canvas.rect().?;
    const anchor: Rect = .{ .x = screen.x + cursor.x, .y = screen.y + cursor.y };
    if (hovered) {
        try tooltip.Tooltip.new(canvas.id).text(message).side(.above).show(ctx);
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

fn vertical_guide(
    canvas: Canvas,
    view: View,
    drawing: *const Drawing,
    options: Options,
    picked: ?Hit,
    point: Point,
) DrawError!void {
    const box = drawing.geometry.area;
    const x = std.math.clamp(point.x, box.x, box.x + box.width);
    const guide_ink: Canvas.LineOptions = .{ .color = .border_variant, .width = 1 };
    try canvas.line(.{ .x = x, .y = box.y }, .{ .x = x, .y = box.y + box.height }, guide_ink);
    const hit = picked orelse return;
    const dot_r: f32 = if (canvas.ctx.metrics.unit == .cell) 0.45 else 3.5;
    for (view.series, 0..) |series, s| {
        if (hit.point >= series.y.len) continue;
        const p = try point_position(view, drawing, options, .{
            .series = @intCast(s),
            .point = hit.point,
        });
        const color = series_color(series, s, options.series_colors);
        try canvas.circle(p, dot_r, .{ .fill = color, .fill_rgba = series.color_rgba });
    }
}

fn draw_column_card(
    canvas: Canvas,
    local: Rect,
    view: View,
    drawing: *const Drawing,
    options: Options,
    picked: Hit,
    cursor: Point,
) DrawError!void {
    const ctx = canvas.ctx;
    if (ctx.metrics.unit == .cell) return;
    const idx: usize = picked.point;

    var header_buf: [plot.LABEL_BYTES_MAX]u8 = undefined;
    const header: []const u8 = if (idx < options.x_tooltip_labels.len)
        options.x_tooltip_labels[idx]
    else if (drawing.mapping.x == .point and idx < drawing.mapping.x.point.len)
        drawing.mapping.x.point[idx]
    else
        plot.number_label(number(idx), &header_buf) catch "";

    var val_bufs: [SERIES_MAX][plot.LABEL_BYTES_MAX]u8 = undefined;
    var val_texts: [SERIES_MAX][]const u8 = undefined;
    var total: f64 = 0;
    var max_name_w: f32 = 0;
    var max_val_w: f32 = 0;
    const row_count = @min(view.series.len, SERIES_MAX);
    for (view.series[0..row_count], 0..) |series, s| {
        const y_val: f64 = if (idx < series.y.len) series.y[idx] else 0;
        total += y_val;
        val_texts[s] = try format_tick_value(options.y_tick_format, y_val, &val_bufs[s]);
        max_name_w = @max(max_name_w, ctx.text_size(.small, series.name).width);
        max_val_w = @max(max_val_w, ctx.text_size(.small, val_texts[s]).width);
    }
    var total_buf: [plot.LABEL_BYTES_MAX]u8 = undefined;
    const total_text = try format_tick_value(options.y_tick_format, total, &total_buf);
    max_name_w = @max(max_name_w, ctx.text_size(.small, "Total").width);
    max_val_w = @max(max_val_w, ctx.text_size(.small, total_text).width);
    const header_w = ctx.text_size(.small, header).width;

    const line_h = @max(1, ctx.text_size(.small, "Ag").height);
    const pad_x: f32 = 10;
    const pad_y: f32 = 8;
    const dot_d: f32 = 7;
    const dot_gap: f32 = 6;
    const col_gap: f32 = 16;
    const row_h = line_h + 3;
    const show_total = row_count > 1;
    const divider_h: f32 = if (show_total) 9 else 0;
    const content_w = @max(header_w, dot_d + dot_gap + max_name_w + col_gap + max_val_w);
    const card_w = @min(local.width - 8, @max(144, content_w + 2 * pad_x));
    const card_h = pad_y * 2 + row_h + row_h * @as(f32, @floatFromInt(row_count)) +
        divider_h + (if (show_total) row_h else 0);

    const area = drawing.geometry.area;
    const prefer_right = cursor.x + 12 + card_w <= local.x + local.width - 4;
    const raw_x = if (prefer_right) cursor.x + 12 else cursor.x - 12 - card_w;
    const max_x = @max(local.x + 4, local.x + local.width - card_w - 4);
    const card_x = std.math.clamp(raw_x, local.x + 4, max_x);
    const card_y = std.math.clamp(
        area.y + 4,
        local.y + 4,
        @max(local.y + 4, local.y + local.height - card_h - 4),
    );
    const card: Rect = .{ .x = card_x, .y = card_y, .width = card_w, .height = card_h };
    try canvas.draw_rect(card, .{
        .fill = .raised,
        .stroke = .border_variant,
        .stroke_width = 1,
        .radius = 8,
    });

    var y = card_y + pad_y;
    try canvas.text(.{ .x = card_x + pad_x, .y = y }, header, .{
        .role = .small,
        .color = .muted,
        .anchor = .start,
        .baseline = .top,
    });
    y += row_h;

    for (view.series[0..row_count], 0..) |series, s| {
        const color = series_color(series, s, options.series_colors);
        const cy = y + line_h * 0.5;
        try canvas.circle(.{ .x = card_x + pad_x + dot_d * 0.5, .y = cy }, dot_d * 0.5, .{
            .fill = color,
            .fill_rgba = series.color_rgba,
        });
        try canvas.text(.{ .x = card_x + pad_x + dot_d + dot_gap, .y = y }, series.name, .{
            .role = .small,
            .color = .muted,
            .anchor = .start,
            .baseline = .top,
        });
        try canvas.text(.{ .x = card_x + card_w - pad_x, .y = y }, val_texts[s], .{
            .role = .small,
            .color = .strong,
            .anchor = .end,
            .baseline = .top,
        });
        y += row_h;
    }

    if (show_total) {
        const div_y = y + 4;
        try canvas.line(
            .{ .x = card_x + pad_x, .y = div_y },
            .{ .x = card_x + card_w - pad_x, .y = div_y },
            .{ .color = .border_variant, .width = 1 },
        );
        y += divider_h;
        try canvas.text(.{ .x = card_x + pad_x, .y = y }, "Total", .{
            .role = .small,
            .color = .muted,
            .anchor = .start,
            .baseline = .top,
        });
        try canvas.text(.{ .x = card_x + card_w - pad_x, .y = y }, total_text, .{
            .role = .small,
            .color = .strong,
            .anchor = .end,
            .baseline = .top,
        });
    }
}
