//! Draw parsed reply fences with the client kit. No wire or file access.
const std = @import("std");
const ymui = @import("ymui");
const rich_block = @import("rich_block.zig");
const Context = ymui.Context;
const Canvas = ymui.Canvas;
const plot = ymui.plot;
const chart = ymui.chart;
const Table = ymui.table;
const Color = ymui.command.ColorToken;

pub const ROWS_MAX = 64;
pub const BLOCKS_PER_ROW_MAX = 8;
const TABLE_VISIBLE_MAX = 8;
const BLOCK_LINES = 12;
const PLOT_PATH_POINTS_MAX = 116;
const PLOT_ITEMS_MAX = 24;

pub const Cache = struct {
    entries: [ROWS_MAX]Entry = @splat(.{}),
    clock: u64 = 0,
    parses: u64 = 0,

    pub const Key = struct { row: u32, text_hash: u64, block: u8 };

    const Entry = struct {
        key: Key = undefined,
        last_use: u64 = 0,
        arena: std.heap.ArenaAllocator.State = .{},
        parsed: rich_block.Result = undefined,
    };

    pub fn clear(cache: *Cache, gpa: std.mem.Allocator) void {
        for (&cache.entries) |*entry| {
            entry.arena.promote(gpa).deinit();
            entry.* = .{};
        }
        cache.clock = 0;
    }

    /// The result is borrowed until the next cache access.
    pub fn get(
        cache: *Cache,
        gpa: std.mem.Allocator,
        key: Key,
        info: rich_block.Info,
        bytes: []const u8,
    ) *const rich_block.Result {
        std.debug.assert(key.block < BLOCKS_PER_ROW_MAX);
        cache.clock += 1;
        var oldest: u8 = 0;
        for (&cache.entries, 0..) |*entry, index| {
            if (entry.last_use != 0 and std.meta.eql(entry.key, key)) {
                entry.last_use = cache.clock;
                return &entry.parsed;
            }
            if (entry.last_use < cache.entries[oldest].last_use) oldest = @intCast(index);
        }
        const entry = &cache.entries[oldest];
        entry.arena.promote(gpa).deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const parsed = rich_block.parse(arena.allocator(), info, bytes);
        entry.* = .{ .key = key, .last_use = cache.clock, .arena = arena.state, .parsed = parsed };
        cache.parses +|= 1;
        return &entry.parsed;
    }
};

pub fn height(ctx: *const Context, width: f32) f32 {
    if (ctx.metrics.unit == .cell) return BLOCK_LINES * ctx.metrics.line;
    const scale = ctx.metrics.line / 20;
    return std.math.clamp(width / 2, 160 * scale, 320 * scale);
}

pub const Options = struct {
    key: ymui.id.Key = .none,
    width: f32,
    height: f32,
};

/// Always reserve the same outer height, including on the first frame before canvas layout.
pub fn draw(
    ctx: *Context,
    src: std.lang.SourceLocation,
    parsed: *const rich_block.Result,
    options: Options,
) ymui.context.Error!void {
    _ = try ymui.column_begin(ctx, src, .{
        .key = options.key,
        .tag = "rich_block",
        .width = .{ .fixed = options.width },
        .height = .{ .fixed = options.height },
        .clip_x = true,
        .clip_y = true,
        .fill = .raised,
    });
    defer ymui.column_end(ctx);
    switch (parsed.*) {
        .chart => |spec| draw_chart(ctx, spec, options.height) catch |err| {
            if (as_context_error(err)) |cause| return cause;
            try cannot_draw(ctx);
        },
        .plot => |spec| draw_plot(ctx, spec, options.height) catch |err| {
            if (as_context_error(err)) |cause| return cause;
            try cannot_draw(ctx);
        },
        .table => |spec| try draw_table(ctx, spec, options.width),
        .failed => unreachable, // The timeline keeps the code block and adds a diagnostic.
    }
}

fn as_context_error(err: (chart.Error || plot.DrawError)) ?ymui.context.Error {
    inline for (@typeInfo(ymui.context.Error).error_set.error_names.?) |name| {
        const cause = @field(ymui.context.Error, name);
        if (err == cause) return cause;
    }
    return null;
}

fn cannot_draw(ctx: *Context) ymui.context.Error!void {
    _ = try ymui.label(ctx, @src(), "Cannot draw this data", .{ .color = .muted });
}

const Domain = struct {
    x: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) },
    y: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) },

    fn add(domain: *Domain, point: rich_block.Point) void {
        domain.x.start = @min(domain.x.start, point.x);
        domain.x.end = @max(domain.x.end, point.x);
        domain.y.start = @min(domain.y.start, point.y);
        domain.y.end = @max(domain.y.end, point.y);
    }
};

fn scale_of(axis: rich_block.Axis, values: plot.Span) plot.Scale {
    const span: plot.Span = if (values.start <= values.end) values else .{ .start = 1, .end = 1 };
    return switch (axis.kind) {
        .linear => .{ .linear = span },
        .time => .{ .time = span },
        .log => .{ .log = span },
        .category => .{ .category = axis.categories },
    };
}

const ChartValues = [rich_block.POINTS_PER_SERIES_MAX]f64;

fn draw_chart(ctx: *Context, spec: rich_block.ChartSpec, extent: f32) chart.Error!void {
    std.debug.assert(spec.series.len <= rich_block.SERIES_MAX);
    var domain: Domain = .{};
    var series: [rich_block.SERIES_MAX]chart.Series = undefined;
    var xs: [rich_block.SERIES_MAX]ChartValues = undefined;
    var ys: [rich_block.SERIES_MAX]ChartValues = undefined;
    for (spec.series, 0..) |item, index| {
        std.debug.assert(item.points.len <= rich_block.POINTS_PER_SERIES_MAX);
        for (item.points, xs[index][0..item.points.len], ys[index][0..item.points.len]) |p, *x, *y| {
            domain.add(p);
            x.* = p.x;
            y.* = p.y;
        }
        series[index] = .{
            .name = item.name,
            .x = xs[index][0..item.points.len],
            .y = ys[index][0..item.points.len],
        };
    }
    if (spec.histogram) |histogram| {
        std.debug.assert(histogram.values.len <= rich_block.POINTS_PER_SERIES_MAX);
        for (histogram.values) |value| domain.add(.{ .x = value, .y = 1 });
    }
    var heat_values: [rich_block.HEATMAP_SIDE_MAX * rich_block.HEATMAP_SIDE_MAX]f64 = undefined;
    const items = series[0..spec.series.len];
    const data: chart.Data = switch (spec.kind) {
        .line => .{ .line = items },
        .area => .{ .area = items },
        .bar => .{ .bar = items },
        .scatter => .{ .scatter = items },
        .pie => .{ .pie = items[0] },
        .sparkline => .{ .sparkline = items },
        .histogram => .{ .histogram = .{
            .values = spec.histogram.?.values,
            .bins = spec.histogram.?.bins,
        } },
        .heatmap => data: {
            const heatmap = spec.heatmap.?;
            std.debug.assert(heatmap.values.len <= heat_values.len);
            for (heatmap.values, heat_values[0..heatmap.values.len]) |value, *out| {
                out.* = value orelse 0;
            }
            break :data .{ .heatmap = .{
                .values = heat_values[0..heatmap.values.len],
                .columns = @intCast(spec.x.categories.len),
                .rows = @intCast(spec.y.categories.len),
            } };
        },
    };
    _ = try chart.chart(ctx, @src(), data, .{
        .tag = "rich_chart",
        .height = .{ .fixed = extent },
        .title = spec.title,
        .x_label = spec.x.label,
        .y_label = if (spec.y.label.len != 0) spec.y.label else spec.unit,
        .x_scale = if (spec.x.kind == .linear) null else scale_of(spec.x, domain.x),
        .y_scale = if (spec.y.kind == .linear) null else scale_of(spec.y, domain.y),
        .legend = if (spec.legend) .show else .hide,
        .stacked = spec.stacked,
    });
}

fn draw_plot(ctx: *Context, spec: rich_block.PlotSpec, extent: f32) plot.DrawError!void {
    const canvas = try Canvas.canvas_begin(ctx, @src(), .{
        .tag = "rich_plot",
        .label = "Plot",
        .height = .{ .fixed = extent },
    });
    defer Canvas.canvas_end(ctx);
    const screen = canvas.rect() orelse return;
    const bounds: Canvas.Rect = .{ .width = screen.width, .height = screen.height };
    var domain: Domain = .{};
    std.debug.assert(spec.marks.len <= rich_block.MARKS_MAX);
    for (spec.marks) |mark| {
        std.debug.assert(mark.data.len <= rich_block.POINTS_PER_SERIES_MAX);
        for (mark.data) |point| domain.add(point);
    }
    const x = scale_of(spec.x, domain.x);
    const y = scale_of(spec.y, domain.y);
    const options: plot.LayoutOptions = .{
        .x = .{ .scale = x, .name = spec.x.label },
        .y = .{ .scale = y, .name = spec.y.label },
    };
    const layout = try plot.axis_layout(ctx, bounds, options);
    try layout.grid(canvas);
    if (layout.area.width > 0 and layout.area.height > 0) {
        try canvas.clip_push(layout.area);
        defer canvas.clip_pop();
        const mapping: Mapping = .{ .x = x, .y = y, .area = layout.area };
        for (spec.marks, 0..) |mark, index| try draw_mark(canvas, mapping, mark, index);
    }
    try layout.labels(canvas, options);
}

const Mapping = struct {
    x: plot.Scale,
    y: plot.Scale,
    area: Canvas.Rect,

    fn point(mapping: Mapping, value: rich_block.Point) plot.Error!Canvas.Point {
        const x: f32 = @floatCast(try mapping.x.unit_part(value.x));
        const y: f32 = @floatCast(try mapping.y.unit_part(value.y));
        return .{
            .x = mapping.area.x + mapping.area.width * x,
            .y = mapping.area.y + mapping.area.height * (1 - y),
        };
    }
};

fn mark_color(color: ?rich_block.Color, index: usize) Color {
    return switch (color orelse return chart.palette[index % chart.palette.len]) {
        .accent => .accent,
        .success => .success,
        .warning => .warning,
        .danger => .danger,
        .muted => .muted,
        .series1, .series2, .series3, .series4, .series5, .series6, .series7, .series8 => |value| {
            return chart.palette[@backingInt(value) - @backingInt(rich_block.Color.series1)];
        },
    };
}

fn draw_mark(canvas: Canvas, mapping: Mapping, mark: rich_block.Mark, index: usize) plot.DrawError!void {
    if (mark.data.len == 0) return;
    const color = mark_color(mark.color, index);
    const stroke = plot.stroke_width(canvas.ctx);
    const left = mapping.area.x;
    const right = left + mapping.area.width;
    const domain = try mapping.y.domain();
    const zero = (try mapping.point(.{
        .x = (try mapping.x.domain()).start,
        .y = std.math.clamp(0, domain.start, domain.end),
    })).y;
    switch (mark.kind) {
        .line, .area => {
            var points: [PLOT_PATH_POINTS_MAX + 2]Canvas.Point = undefined;
            const count = @min(mark.data.len, PLOT_PATH_POINTS_MAX);
            for (points[0..count], 0..) |*point, offset| {
                point.* = try mapping.point(sample(mark.data, offset, count));
            }
            if (mark.kind == .area) {
                points[count] = .{ .x = points[count - 1].x, .y = zero };
                points[count + 1] = .{ .x = points[0].x, .y = zero };
                try canvas.polygon(points[0 .. count + 2], .{ .fill = color, .alpha = 0.32 });
            }
            try canvas.polyline(points[0..count], .{ .color = color, .width = stroke });
        },
        .point, .bar, .rule, .text => {
            const count = @min(mark.data.len, PLOT_ITEMS_MAX);
            const bar = @max(stroke, mapping.area.width / @as(f32, @floatFromInt(count)) * 0.6);
            for (0..count) |offset| {
                const point = try mapping.point(sample(mark.data, offset, count));
                switch (mark.kind) {
                    .point => try canvas.draw_rect(.{
                        .x = point.x - stroke,
                        .y = point.y - stroke,
                        .width = stroke * 2,
                        .height = stroke * 2,
                    }, .{ .fill = color }),
                    .bar => try canvas.draw_rect(.{
                        .x = point.x - bar / 2,
                        .y = @min(point.y, zero),
                        .width = bar,
                        .height = @abs(point.y - zero),
                    }, .{ .fill = color }),
                    .rule => try canvas.line(
                        .{ .x = left, .y = point.y },
                        .{ .x = right, .y = point.y },
                        .{ .color = color, .width = stroke },
                    ),
                    .text => try canvas.text(point, mark.label, .{ .role = .small, .color = color }),
                    .line, .area => unreachable,
                }
            }
        },
    }
}

fn sample(points: []const rich_block.Point, index: usize, count: usize) rich_block.Point {
    std.debug.assert(points.len <= rich_block.POINTS_PER_SERIES_MAX);
    std.debug.assert(index < count and count <= points.len);
    return points[if (count == 1) 0 else index * (points.len - 1) / (count - 1)];
}

fn draw_table(ctx: *Context, spec: rich_block.TableSpec, width: f32) ymui.context.Error!void {
    std.debug.assert(spec.columns.len <= rich_block.TABLE_COLUMNS_MAX);
    std.debug.assert(spec.row_count <= rich_block.TABLE_ROWS_MAX);
    var columns: [rich_block.TABLE_COLUMNS_MAX]Table.Column = undefined;
    for (spec.columns, columns[0..spec.columns.len]) |column, *out| {
        out.* = .{
            .heading = column.name,
            .alignment = switch (column.alignment) {
                .left => .left,
                .right => .right,
                .center => .center,
            },
        };
    }
    var table = try Table.table_begin(ctx, @src(), columns[0..spec.columns.len], spec.row_count, .{
        .tag = "rich_table",
        .width = width,
        .row_height = ctx.metrics.line,
        .visible_rows = TABLE_VISIBLE_MAX,
        .variant = .borderless,
        .caption = spec.caption,
    });
    for (table.first..table.end) |index| {
        _ = try table.row(ctx, .{ .body = @intCast(index) }, .{});
        for (spec.row(@intCast(index))) |cell| try table.cell(ctx, cell, .{});
        table.row_end(ctx);
    }
    try table.table_end(ctx);
}
