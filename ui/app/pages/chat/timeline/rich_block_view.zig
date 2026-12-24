//! Draw parsed reply fences with the client kit. No wire or file access.
const std = @import("std");
const titan = @import("titan");
const rich_block = @import("rich_block.zig");
const Context = titan.Context;
const Canvas = titan.Canvas;
const plot = titan.plot;
const chart = titan.chart;
const Table = titan.table;
const Color = titan.command.ColorToken;
const elements = titan.elements;
const div = elements.div;

pub const CACHE_ENTRIES_MAX = 64;
pub const BLOCKS_PER_ROW_MAX = 8;
const TABLE_VISIBLE_MAX = 8;
const BLOCK_LINES = 12;
const PLOT_PATH_POINTS_MAX = 116;
const PLOT_ITEMS_MAX = 24;
const HEAT_BATCH_MAX = Canvas.OPS_MAX - 96;
// Match the chart component, which groups any remaining pie slices as Other.
const PIE_SLICES_MAX = 64;
const DrawError = chart.Error || plot.DrawError;
const CELL_COLUMNS_MAX = 96;
const CELL_DATA_ROWS_MAX = 8;

pub const Cache = struct {
    entries: [CACHE_ENTRIES_MAX]Entry = @splat(.{}),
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

pub fn height(ctx: *const Context, width: f32, info: rich_block.Info) f32 {
    if (ctx.metrics.unit == .cell or info == .table) return BLOCK_LINES * ctx.metrics.line;
    const scale = ctx.metrics.line / 20;
    return std.math.clamp(width / 2, 160 * scale, 320 * scale);
}

/// The source span belongs to the frame that asked for the PNG.
pub const ExportRequest = struct {
    info: rich_block.Info,
    source: titan.event.Span,
    size: titan.metrics.Size,
};

pub const Options = struct {
    key: titan.id.Key = .none,
    width: f32,
    height: f32,
    source: []const u8,
    focus: bool = false,
    show_toolbar: bool = true,
    export_request: ?*?ExportRequest = null,
    viewport_top: ?f32 = null,
    viewport_bottom: ?f32 = null,
    moved: bool = false,
};

const WHEEL_EVENTS_MAX = 4096;

pub const WheelRouter = struct {
    count: u8 = 0,
    targets: [CACHE_ENTRIES_MAX]WheelTarget = undefined,

    pub const Mask = std.bit_set.Static(WHEEL_EVENTS_MAX);

    pub fn add(router: *WheelRouter, target: ?WheelTarget) void {
        if (router.count == router.targets.len) return;
        router.targets[router.count] = target orelse return;
        router.count += 1;
    }

    /// The outer list sees the events first. Keep inner wheels out of that list only.
    pub fn mask_outer(router: *WheelRouter, ctx: *Context, outer: titan.Id) Mask {
        var mask: Mask = .empty;
        defer router.count = 0;
        const viewport = ctx.box_of(outer) orelse return mask;
        if (router.count == 0) return mask;
        const events = ctx.frame_events();
        for (events[0..@min(events.len, WHEEL_EVENTS_MAX)], 0..) |*event, index| {
            if (event.handled or event.data != .wheel) continue;
            if (!viewport.contains(event.data.wheel.position)) continue;
            for (router.targets[0..router.count]) |item| {
                var target = ctx.target_of(item.id) orelse continue;
                switch (item.kind) {
                    .table => {
                        if (!event.data.wheel.mods.is_none()) continue;
                        const down, _ = titan.scroll.wheel_axes(event.data.wheel);
                        if (!std.math.isFinite(down) or down == 0) continue;
                        const can_move = (down < 0 and item.can_up) or
                            (down > 0 and item.can_down);
                        if (!can_move) continue;
                        target.box.y += ctx.metrics.line;
                        target.box.height = TABLE_VISIBLE_MAX * ctx.metrics.line;
                    },
                    .chart => if (!event.data.wheel.mods.ctrl) continue,
                }
                if (ctx.match(event, target, @src()) != .yes) continue;
                event.handled = true;
                mask.set(index);
                break;
            }
        }
        return mask;
    }

    pub fn unmask_inner(ctx: *Context, mask: Mask) void {
        const events = ctx.frame_events();
        var indices = mask.iterator(.{});
        while (indices.next()) |index| events[index].handled = false;
    }
};

const WheelTarget = struct {
    id: titan.Id,
    kind: enum { table, chart },
    can_up: bool = false,
    can_down: bool = false,
};

pub const DrawResult = struct {
    card: titan.Id,
    wheel: ?WheelTarget = null,
};

/// Always reserve the same outer height, including on the first frame before canvas layout.
pub fn draw(
    ctx: *Context,
    src: std.lang.SourceLocation,
    parsed: *const rich_block.Result,
    options: Options,
) titan.context.Error!DrawResult {
    const card = try ctx.make_id(src, options.key);
    var tree = elements.open(ctx);
    defer tree.close();
    const column = try tree.begin(ctx, div().with_id(card).flex_col().tag("rich_block")
        .w(.{ .fixed = options.width }).h(.{ .fixed = options.height }).overflow_hidden()
        .bg(.raised));
    defer column.end(ctx);
    const toolbar_height = if (options.show_toolbar) ctx.metrics.control_height(.compact) else 0;
    if (options.show_toolbar) {
        if (try toolbar(ctx, card, options, toolbar_height)) {
            const info: rich_block.Info = switch (parsed.*) {
                .chart => .chart,
                .plot => .plot,
                .table => .table,
                .failed => return .{ .card = card },
            };
            options.export_request.?.* = .{
                .info = info,
                .source = try ctx.add_text(options.source),
                .size = .{ .width = options.width, .height = options.height },
            };
        }
    }
    var caption_buffer: [64]u8 = undefined;
    const caption = sample_caption(parsed, &caption_buffer);
    const extent = @max(0, options.height - toolbar_height -
        if (caption.len > 0) ctx.metrics.line else @as(f32, 0));
    var wheel: ?WheelTarget = null;
    switch (parsed.*) {
        .chart => |spec| {
            if (ctx.metrics.unit == .cell) {
                try draw_cell_chart(ctx, spec, options.width);
            } else {
                wheel = draw_chart(ctx, card, spec, extent) catch |err| block: {
                    if (as_context_error(err)) |cause| return cause;
                    try cannot_draw(ctx);
                    break :block null;
                };
            }
        },
        .plot => |spec| draw_plot(ctx, spec, extent) catch |err| {
            if (as_context_error(err)) |cause| return cause;
            try cannot_draw(ctx);
        },
        .table => |spec| wheel = try draw_table(ctx, spec, options.width),
        .failed => try cannot_draw(ctx), // Only possible on allocation failure after eviction.
    }
    if (caption.len > 0) {
        _ = try titan.label(ctx, @src(), caption, .{ .color = .muted, .wrap = .none });
    }
    return .{ .card = card, .wheel = wheel };
}

/// Computes the vertical offset (relative to `block_top`) for a sticky Copy toolbar
/// of height `button_height` inside a block spanning `[block_top, block_top + block_height]`
/// within a viewport band `[viewport_top, viewport_bottom]`.
/// Clamps into `[0, max(0, block_height - button_height)]` so the button stays reachable at
/// the top-right of the visible slice without overlapping the bottom edge or spilling out.
pub fn sticky_copy_offset(
    block_top: f32,
    block_height: f32,
    viewport_top: f32,
    viewport_bottom: f32,
    button_height: f32,
) f32 {
    if (block_height <= button_height) return 0;
    const max_offset = block_height - button_height;
    const visible_top = @max(block_top, viewport_top);
    const visible_bottom = @min(block_top + block_height, viewport_bottom);
    if (visible_bottom <= visible_top) {
        return if (block_top < viewport_top) max_offset else 0;
    }
    const desired = visible_top - block_top;
    const visible_cap = @max(0, visible_bottom - block_top - button_height);
    return std.math.clamp(desired, 0, @min(max_offset, visible_cap));
}

fn toolbar(
    ctx: *Context,
    card: titan.Id,
    options: Options,
    extent: f32,
) titan.context.Error!bool {
    const StickyState = struct {
        card_y: f32 = std.math.nan(f32),
    };
    const sticky_state = try ctx.state(StickyState, card, 1, .{});
    const tab = try ctx.tab_stop(card, .stop, 0);
    const target_opt = ctx.target_of(card);
    const hovered = if (target_opt) |target| ctx.hovered(target) else false;
    const vp_top = options.viewport_top orelse 0;
    const vp_bottom = options.viewport_bottom orelse ctx.metrics.size.height;
    const sticky_y: f32, const visible: bool = if (target_opt) |target| blk: {
        const block_h = if (target.box.height > 0) target.box.height else options.height;
        const is_vis = target.box.y + block_h > vp_top and target.box.y < vp_bottom;
        const moved_card = std.math.isNan(sticky_state.card_y) or
            @abs(target.box.y - sticky_state.card_y) > 0.5;
        if (options.moved or moved_card) {
            sticky_state.card_y = target.box.y;
            ctx.refresh(@src());
        }
        break :blk .{
            sticky_copy_offset(target.box.y, block_h, vp_top, vp_bottom, extent),
            is_vis,
        };
    } else blk: {
        if (options.moved) ctx.refresh(@src());
        break :blk .{ 0, false };
    };
    const row = try ctx.make_id(@src(), .none);
    const float_sticky = sticky_y > 0 and visible;
    var tree = elements.open(ctx);
    defer tree.close();
    if (float_sticky) {
        const spacer = try tree.begin(ctx, div().w(.grow).h(.{ .fixed = extent }));
        spacer.end(ctx);
        try open_clipped_float(ctx, row, .{
            .width = .{ .fixed = options.width },
            .height = .{ .fixed = extent },
            .align_y = .center,
        }, sticky_y, true, ctx.layer.z() + 1);
        defer close_clipped_float(ctx);
        return toolbar_buttons(ctx, row, options, hovered, tab.focused, tab.activated);
    }
    var open_row = try tree.begin(
        ctx,
        div().with_id(row).w(.grow).h(.{ .fixed = extent }).items_center(),
    );
    defer open_row.end(ctx);
    return toolbar_buttons(ctx, row, options, hovered, tab.focused, tab.activated);
}

fn close_clipped_float(ctx: *Context) void {
    ctx.close();
}

fn open_clipped_float(
    ctx: *Context,
    id: titan.Id,
    box: titan.element.BoxOptions,
    offset_y: f32,
    passthrough: bool,
    z_index: i16,
) titan.context.Error!void {
    var decl = titan.element.box_declaration(ctx, box);
    decl.floating = .{
        .attach_to = .parent,
        .attach_points = .{ .element = .left_top, .parent = .left_top },
        .clip_to = .attached_parent,
        .offset = .{ .x = 0, .y = offset_y },
        .pointer_capture_mode = if (passthrough) .passthrough else .capture,
        .z_index = z_index,
    };
    try ctx.open(id, decl, .{});
}

fn toolbar_buttons(
    ctx: *Context,
    row: titan.Id,
    options: Options,
    hovered: bool,
    tab_focused: bool,
    tab_activated: bool,
) titan.context.Error!bool {
    const copy_src = @src();
    const copy_id = titan.id.make(row, copy_src, .none);
    const export_src = @src();
    const export_id = titan.id.make(row, export_src, .none);
    const active = ctx.capture == copy_id or ctx.focus == copy_id or
        ctx.capture == export_id or ctx.focus == export_id;
    if (!hovered and !tab_focused and !options.focus and !active) return false;
    var row_tree = elements.open(ctx);
    defer row_tree.close();
    try row_tree.lower(ctx, div().w(.grow).h(.grow));
    const clicked = try titan.Button.wide(ctx, copy_src, "Copy", .{
        .tag = "copy_rich_block",
        .size = .compact,
    });
    if (clicked or tab_activated) try ctx.copy(options.source);
    if (options.export_request == null) return false;
    return titan.Button.wide(ctx, export_src, "Export PNG", .{
        .tag = "export_rich_block",
        .size = .compact,
    });
}

fn sample_caption(parsed: *const rich_block.Result, buffer: *[64]u8) []const u8 {
    var kept: u32 = 0;
    var total: u32 = 0;
    switch (parsed.*) {
        .chart => |spec| {
            std.debug.assert(spec.series.len <= rich_block.SERIES_MAX);
            for (spec.series) |item| {
                const from = item.downsampled_from orelse continue;
                kept += @intCast(item.points.len);
                total += from;
            }
            if (spec.histogram) |histogram| {
                if (histogram.downsampled_from) |from| {
                    kept = @intCast(histogram.values.len);
                    total = from;
                }
            }
        },
        .plot => |spec| {
            std.debug.assert(spec.marks.len <= rich_block.MARKS_MAX);
            for (spec.marks) |item| {
                const from = item.downsampled_from orelse continue;
                kept += @intCast(item.data.len);
                total += from;
            }
        },
        .table, .failed => {},
    }
    if (total == 0) return "";
    return std.mem.print(buffer, "{d} of {d} points", .{ kept, total }) catch unreachable;
}

fn as_context_error(err: DrawError) ?titan.context.Error {
    inline for (@typeInfo(titan.context.Error).error_set.error_names.?) |name| {
        const cause = @field(titan.context.Error, name);
        if (err == cause) return cause;
    }
    return null;
}

fn cannot_draw(ctx: *Context) titan.context.Error!void {
    _ = try titan.label(ctx, @src(), "Cannot draw this data", .{ .color = .muted });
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

fn draw_chart(
    ctx: *Context,
    card: titan.Id,
    spec: rich_block.ChartSpec,
    extent: f32,
) DrawError!?WheelTarget {
    if (spec.heatmap) |heatmap| {
        if (heatmap.dropped > 0) {
            try sparse_heatmap(ctx, spec, heatmap, extent);
            return null;
        }
    }
    std.debug.assert(spec.series.len <= rich_block.SERIES_MAX);
    var domain: Domain = .{};
    var series: [rich_block.SERIES_MAX]chart.Series = undefined;
    var xs: [rich_block.SERIES_MAX]ChartValues = undefined;
    var ys: [rich_block.SERIES_MAX]ChartValues = undefined;
    for (spec.series, 0..) |item, index| {
        std.debug.assert(item.points.len <= rich_block.POINTS_PER_SERIES_MAX);
        for (item.points, 0..) |point, offset| {
            domain.add(point);
            xs[index][offset] = point.x;
            ys[index][offset] = point.y;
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
                out.* = value.?;
            }
            break :data .{ .heatmap = .{
                .values = heat_values[0..heatmap.values.len],
                .columns = @intCast(spec.x.categories.len),
                .rows = @intCast(spec.y.categories.len),
            } };
        },
    };
    const chart_src = @src();
    const id = titan.id.make(card, chart_src, .none);
    const x_scalable = spec.x.kind != .category and domain.x.start < domain.x.end;
    const y_scalable = spec.y.kind != .category and domain.y.start < domain.y.end;
    const zoomable = (spec.kind == .line or spec.kind == .scatter) and (x_scalable or y_scalable);
    const view = if (zoomable) try ctx.state(ChartView, card, 0, .{}) else null;
    if (view) |state| state.input(ctx, id);
    const x = if (view != null and x_scalable) view.?.x else AxisView{};
    const y = if (view != null and y_scalable) view.?.y else AxisView{};
    const drawn = try chart.chart(ctx, chart_src, data, .{
        .tag = "rich_chart",
        .height = .{ .fixed = extent },
        .title = spec.title,
        .x_label = spec.x.label,
        .y_label = if (spec.y.label.len != 0) spec.y.label else spec.unit,
        .x_scale = x.scale(spec.x, domain.x),
        .y_scale = y.scale(spec.y, domain.y),
        .legend = if (spec.legend) .show else .hide,
        .stacked = spec.stacked,
    });
    if (view) |state| state.area = drawn.area;
    if (drawn.hovered) |hit| try chart_tooltip(ctx, spec, id, hit);
    return if (zoomable) .{ .id = id, .kind = .chart } else null;
}

// Keep the chart's crosshair and anchor, but show all series at the selected x.
fn chart_tooltip(
    ctx: *Context,
    spec: rich_block.ChartSpec,
    id: titan.Id,
    hit: chart.Hit,
) titan.context.Error!void {
    const request = if (ctx.tooltip_request) |*ask| ask else return;
    if (request.owner != id or hit.series >= spec.series.len) return;
    const picked = spec.series[hit.series].points;
    if (hit.point >= picked.len) return;
    const width = 10 * ctx.metrics.line;
    if (spec.kind == .pie) {
        request.text = try pie_tip(ctx, spec.x, picked, hit.point, width);
        return;
    }
    if (spec.series.len <= 1) return;
    std.debug.assert(spec.series.len <= rich_block.SERIES_MAX);
    const line_bytes_max = rich_block.CELL_BYTES_MAX + plot.LABEL_BYTES_MAX + 16;
    var storage: [rich_block.SERIES_MAX * line_bytes_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    const anchor = picked[hit.point];
    for (spec.series, 0..) |series, index| {
        if (series.points.len == 0) continue;
        const point = if (index == hit.series) anchor else nearest_x(series.points, anchor.x);
        var name_buffer: [16]u8 = undefined;
        var name = series.name;
        if (name.len == 0) {
            name = std.mem.print(&name_buffer, "Series {d}", .{index + 1}) catch unreachable;
        }
        const title = plot.fit_text(ctx, .small, name, width);
        var value: [plot.LABEL_BYTES_MAX]u8 = undefined;
        if (writer.buffered().len > 0) writer.writeByte('\n') catch unreachable;
        writer.print("{s}: {s}", .{ title, axis_text(spec.y, point.y, &value) }) catch unreachable;
    }
    request.text = try ctx.add_text(writer.buffered());
}

fn nearest_x(points: []const rich_block.Point, x: f64) rich_block.Point {
    std.debug.assert(points.len > 0 and points.len <= rich_block.POINTS_PER_SERIES_MAX);
    var best = points[0];
    var distance = @abs(@as(f128, best.x) - x);
    for (points[1..]) |point| {
        const delta = @abs(@as(f128, point.x) - x);
        if (delta < distance) {
            best = point;
            distance = delta;
        }
    }
    return best;
}

fn pie_tip(
    ctx: *Context,
    axis: rich_block.Axis,
    points: []const rich_block.Point,
    index: u16,
    width: f32,
) titan.context.Error!titan.event.Span {
    std.debug.assert(points.len <= rich_block.POINTS_PER_SERIES_MAX and index < points.len);
    const grouped = index + 1 == PIE_SLICES_MAX and points.len > PIE_SLICES_MAX;
    var total: f128 = 0;
    var slice: f128 = points[index].y;
    for (points, 0..) |point, offset| {
        total += point.y;
        if (grouped and offset > index) slice += point.y;
    }
    var name_buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
    const name = if (grouped) "Other" else axis_text(axis, points[index].x, &name_buffer);
    const title = plot.fit_text(ctx, .small, name, width);
    const part: f64 = if (total > 0) @floatCast(100 * slice / total) else 0;
    const value: f64 = @floatCast(@min(slice, std.math.floatMax(f64)));
    var number_buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
    var storage: [2 * plot.LABEL_BYTES_MAX + 24]u8 = undefined;
    const text = std.mem.print(&storage, "{s}: {s} ({d:.1}%)", .{
        title, number(value, &number_buffer), part,
    }) catch unreachable;
    return ctx.add_text(text);
}

// The native chart uses plain f64 slices; give sparse heatmaps their own canvas so a hole
// is neither colored nor counted as a synthetic value in the color scale.
fn sparse_heatmap(
    ctx: *Context,
    spec: rich_block.ChartSpec,
    heatmap: rich_block.Heatmap,
    extent: f32,
) DrawError!void {
    const canvas = try Canvas.canvas_begin(ctx, @src(), .{
        .tag = "rich_chart",
        .height = .{ .fixed = extent },
        .label = "Heatmap",
    });
    defer Canvas.canvas_end(ctx);
    const screen = canvas.rect() orelse return;
    const box: Canvas.Rect = .{ .width = screen.width, .height = screen.height };
    const axes: plot.LayoutOptions = .{
        .title = spec.title,
        .x = .{ .scale = .{ .category = spec.x.categories }, .name = spec.x.label },
        .y = .{ .scale = .{ .category = spec.y.categories }, .name = spec.y.label },
    };
    const layout = try plot.axis_layout(ctx, box, axes);
    const area = layout.area;
    if (area.width > 0 and area.height > 0) {
        const columns = spec.x.categories.len;
        const rows = spec.y.categories.len;
        std.debug.assert(columns <= rich_block.HEATMAP_SIDE_MAX);
        std.debug.assert(rows <= rich_block.HEATMAP_SIDE_MAX);
        std.debug.assert(heatmap.values.len == columns * rows and columns != 0 and rows != 0);
        const range = heat_range(heatmap.values);
        if (range.start <= range.end) {
            const grid: HeatGrid = .{
                .area = area,
                .columns = @intCast(columns),
                .rows = @intCast(rows),
                .scale = .{ .linear = range },
            };
            for (0..@divCeil(heatmap.values.len, HEAT_BATCH_MAX)) |batch| {
                const start = batch * HEAT_BATCH_MAX;
                const end = @min(start + HEAT_BATCH_MAX, heatmap.values.len);
                const values = heatmap.values[start..end];
                if (batch == 0) try grid.tiles(canvas, start, values) else {
                    try grid.layer(canvas, screen, start, values);
                }
            }
        } else try plot.empty(canvas, area);
    }
    try layout.labels(canvas, axes);
}

const HeatGrid = struct {
    area: Canvas.Rect,
    columns: u8,
    rows: u8,
    scale: plot.Scale,

    fn tiles(grid: HeatGrid, canvas: Canvas, start: usize, values: []const ?f64) DrawError!void {
        std.debug.assert(values.len <= HEAT_BATCH_MAX);
        const width = grid.area.width / @as(f32, @floatFromInt(grid.columns));
        const tile_height = grid.area.height / @as(f32, @floatFromInt(grid.rows));
        for (values, start..) |cell, index| {
            const value = cell orelse continue;
            const col: f32 = @floatFromInt(index % grid.columns);
            const row: f32 = @floatFromInt(grid.rows - 1 - index / grid.columns);
            const part: f32 = @floatCast(try grid.scale.unit_part(value));
            try canvas.draw_rect(.{
                .x = grid.area.x + col * width,
                .y = grid.area.y + row * tile_height,
                .width = width,
                .height = tile_height,
            }, .{ .fill = .accent, .alpha = 0.12 + 0.88 * part });
        }
    }

    fn layer(
        grid: HeatGrid,
        parent: Canvas,
        screen: Canvas.Rect,
        start: usize,
        values: []const ?f64,
    ) DrawError!void {
        const ctx = parent.ctx;
        const id = try ctx.make_id(@src(), .{ .number = start });
        try open_clipped_float(ctx, id, .{
            .width = .{ .fixed = screen.width },
            .height = .{ .fixed = screen.height },
        }, 0, true, ctx.layer.z());
        defer close_clipped_float(ctx);
        const canvas = try Canvas.canvas_begin(ctx, @src(), .{});
        defer Canvas.canvas_end(ctx);
        try grid.tiles(canvas, start, values);
    }
};

fn heat_range(values: []const ?f64) plot.Span {
    std.debug.assert(values.len <= rich_block.HEATMAP_SIDE_MAX * rich_block.HEATMAP_SIDE_MAX);
    var span: plot.Span = .{ .start = std.math.inf(f64), .end = -std.math.inf(f64) };
    for (values) |cell| {
        const value = cell orelse continue;
        span.start = @min(span.start, value);
        span.end = @max(span.end, value);
    }
    return span;
}

const AxisView = struct {
    start: f32 = 0,
    width: f32 = 1,

    fn pan(view: *AxisView, delta: f32) void {
        view.start = std.math.clamp(view.start + delta, 0, 1 - view.width);
    }

    fn zoom(view: *AxisView, anchor: f32, factor: f32) void {
        const width = std.math.clamp(view.width * factor, 1.0 / 64.0, 1);
        const shift = (view.width - width) * anchor;
        view.width = width;
        view.pan(shift);
    }

    fn scale(view: AxisView, axis: rich_block.Axis, span: plot.Span) ?plot.Scale {
        if (view.width == 1 and axis.kind == .linear) return null;
        const full = scale_of(axis, span);
        if (view.width == 1) return full;
        const unit: plot.Span = .{ .start = 0, .end = 1 };
        const start = full.inverse(view.start, unit) catch return full;
        const end = full.inverse(view.start + view.width, unit) catch return full;
        return scale_of(axis, .{ .start = start, .end = end });
    }
};

const ChartView = struct {
    x: AxisView = .{},
    y: AxisView = .{},
    area: Canvas.Rect = .{},
    drag: ?Canvas.Point = null,

    fn input(view: *ChartView, ctx: *Context, id: titan.Id) void {
        const target = ctx.target_of(id) orelse return;
        if (view.area.width <= 0 or view.area.height <= 0) return;
        if (ctx.capture != id) view.drag = null;
        const area: Canvas.Rect = .{
            .x = target.box.x + view.area.x,
            .y = target.box.y + view.area.y,
            .width = view.area.width,
            .height = view.area.height,
        };
        const events = ctx.frame_events();
        std.debug.assert(events.len <= ctx.options.events_max);
        for (events) |*event| {
            if (ctx.match(event, target, @src()) != .yes) continue;
            switch (event.data) {
                .wheel => |wheel| {
                    if (!wheel.mods.ctrl or !area.contains(wheel.position)) continue;
                    if (!std.math.isFinite(wheel.delta.y)) continue;
                    const steps = std.math.clamp(wheel.delta.y, -4, 4);
                    const factor = std.math.pow(f32, 1.25, steps);
                    view.x.zoom((wheel.position.x - area.x) / area.width, factor);
                    view.y.zoom(1 - (wheel.position.y - area.y) / area.height, factor);
                },
                .mouse => |mouse| {
                    if (mouse.button != .left) continue;
                    switch (mouse.action) {
                        .press => {
                            if (!area.contains(mouse.position)) continue;
                            if (mouse.clicks == 2) {
                                view.x = .{};
                                view.y = .{};
                            } else {
                                if (view.x.width == 1 and view.y.width == 1) continue;
                                view.drag = mouse.position;
                                ctx.capture_set(id);
                            }
                        },
                        .release => {
                            if (view.drag == null) continue;
                            view.drag = null;
                            ctx.capture_release(id);
                        },
                    }
                },
                .motion => |motion| {
                    const before = view.drag orelse continue;
                    view.x.pan((before.x - motion.position.x) / area.width * view.x.width);
                    view.y.pan((motion.position.y - before.y) / area.height * view.y.width);
                    view.drag = motion.position;
                },
                else => continue,
            }
            ctx.handle(event, @src());
        }
    }
};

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

fn draw_mark(
    canvas: Canvas,
    mapping: Mapping,
    mark: rich_block.Mark,
    index: usize,
) plot.DrawError!void {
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
                    .text => try canvas.text(point, mark.label, .{
                        .role = .small,
                        .color = color,
                    }),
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

fn cell_text(ctx: *Context, text: []const u8, color: Color) titan.context.Error!void {
    _ = try titan.label(ctx, @src(), text, .{ .color = color, .wrap = .none });
}

fn draw_cell_chart(ctx: *Context, spec: rich_block.ChartSpec, width: f32) titan.context.Error!void {
    const column = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
        .tag("rich_chart").w(.grow));
    defer column.end(ctx);
    const columns: u16 = @intFromFloat(@min(width, CELL_COLUMNS_MAX));
    if (spec.title.len > 0) try cell_text(ctx, spec.title, .strong);
    std.debug.assert(spec.series.len <= rich_block.SERIES_MAX);
    switch (spec.kind) {
        .line, .area, .scatter, .sparkline => for (spec.series, 0..) |series, index| {
            try cell_series(ctx, series, columns, chart.palette[index], spec.kind != .scatter);
        },
        .bar => try cell_bars(ctx, spec, columns),
        .histogram => try cell_histogram(ctx, spec.histogram.?, columns),
        .pie => try cell_pie(ctx, spec),
        .heatmap => try cell_heatmap(ctx, spec, columns),
    }
}

fn number(value: f64, buffer: *[plot.LABEL_BYTES_MAX]u8) []const u8 {
    return plot.number_label(value, buffer) catch "?";
}

fn write_codepoint(writer: *std.Io.Writer, point: u21) void {
    var bytes: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(point, &bytes) catch unreachable;
    writer.writeAll(bytes[0..len]) catch unreachable;
}

fn cell_series(
    ctx: *Context,
    series: rich_block.Series,
    columns: u16,
    color: Color,
    join: bool,
) titan.context.Error!void {
    const points = series.points;
    std.debug.assert(points.len <= rich_block.POINTS_PER_SERIES_MAX);
    if (points.len == 0 or columns == 0) return;
    var limits: Domain = .{};
    for (points) |point| limits.add(point);
    const scale: plot.Scale = .{ .linear = limits.y };
    var low: [plot.LABEL_BYTES_MAX]u8 = undefined;
    var high: [plot.LABEL_BYTES_MAX]u8 = undefined;
    var stats_buffer: [2 * plot.LABEL_BYTES_MAX + 8]u8 = undefined;
    const stats = std.mem.print(&stats_buffer, "{s}–{s}", .{
        number(limits.y.start, &low), number(limits.y.end, &high),
    }) catch unreachable;
    const name = plot.fit_text(ctx, .ui, series.name, @floatFromInt(columns / 4));
    const stats_width = ctx.text_size(.ui, stats).width;
    const reserved = ctx.text_size(.ui, name).width + stats_width + 2;
    const chart_columns: u16 = @intFromFloat(@max(0, @as(f32, @floatFromInt(columns)) - reserved));
    var bytes: [rich_block.CELL_BYTES_MAX + 3 * CELL_COLUMNS_MAX + 160]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.print("{s} {s} ", .{ name, stats }) catch unreachable;
    if (chart_columns > 0) {
        const count = @min(points.len, @as(usize, chart_columns) * 2);
        const dots = [2][4]u8{ .{ 1, 2, 4, 64 }, .{ 8, 16, 32, 128 } };
        var mask: u8 = 0;
        var last: u8 = 0;
        for (0..count) |index| {
            const part = scale.unit_part(sample(points, index, count).y) catch unreachable;
            const current: u8 = @intFromFloat(@round(3 * (1 - part)));
            const previous = if (index > 0 and join) last else current;
            for (@min(previous, current)..@max(previous, current) + 1) |dot| {
                mask |= dots[index % 2][dot];
            }
            if (index % 2 == 1 or index + 1 == count) {
                write_codepoint(&writer, 0x2800 + @as(u21, mask));
                mask = 0;
            }
            last = current;
        }
    }
    try cell_text(ctx, writer.buffered(), color);
}

fn axis_text(axis: rich_block.Axis, value: f64, buffer: *[plot.LABEL_BYTES_MAX]u8) []const u8 {
    const count: f64 = @floatFromInt(axis.categories.len);
    if (axis.kind == .category and value >= 0 and value < count) {
        return axis.categories[@intFromFloat(value)];
    }
    return number(value, buffer);
}

fn cell_bar(
    ctx: *Context,
    title: []const u8,
    value: f64,
    limit: f64,
    columns: u16,
    color: Color,
) titan.context.Error!void {
    var value_buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
    const name = plot.fit_text(ctx, .ui, title, @floatFromInt(columns / 3));
    const text = number(value, &value_buffer);
    const taken = ctx.text_size(.ui, name).width + ctx.text_size(.ui, text).width + 2;
    const available: f32 = @max(0, @as(f32, @floatFromInt(columns)) - taken);
    const part = if (limit > 0) @abs(value) / limit else 0;
    const eighths: u16 = @intFromFloat(@round(8 * available * part));
    var bytes: [rich_block.CELL_BYTES_MAX + 3 * CELL_COLUMNS_MAX + 80]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.print("{s} {s} ", .{ name, text }) catch unreachable;
    for (0..eighths / 8) |_| write_codepoint(&writer, 0x2588);
    if (eighths % 8 != 0) write_codepoint(&writer, 0x2590 - eighths % 8);
    try cell_text(ctx, writer.buffered(), color);
}

fn cell_bars(ctx: *Context, spec: rich_block.ChartSpec, columns: u16) titan.context.Error!void {
    var limit: f64 = 0;
    for (spec.series) |series| {
        std.debug.assert(series.points.len <= rich_block.POINTS_PER_SERIES_MAX);
        for (series.points) |point| limit = @max(limit, @abs(point.y));
    }
    var shown: u8 = 0;
    // Show the first categories. Interleave series so a long first series cannot own all rows.
    for (0..CELL_DATA_ROWS_MAX) |row| {
        for (spec.series, 0..) |series, index| {
            if (shown == CELL_DATA_ROWS_MAX) return;
            if (row >= series.points.len) continue;
            const point = series.points[row];
            var label: [plot.LABEL_BYTES_MAX]u8 = undefined;
            const title = axis_text(spec.x, point.x, &label);
            try cell_bar(ctx, title, point.y, limit, columns, chart.palette[index]);
            shown += 1;
        }
    }
}

fn cell_histogram(
    ctx: *Context,
    histogram: rich_block.Histogram,
    columns: u16,
) titan.context.Error!void {
    if (histogram.values.len == 0) return;
    std.debug.assert(histogram.values.len <= rich_block.POINTS_PER_SERIES_MAX);
    var low: f64 = histogram.values[0];
    var high = low;
    for (histogram.values) |value| {
        low = @min(low, value);
        high = @max(high, value);
    }
    const rows = @min(histogram.bins, CELL_DATA_ROWS_MAX);
    const span = @as(f128, high) - low;
    var counts: [CELL_DATA_ROWS_MAX]u16 = @splat(0);
    var limit: u16 = 0;
    for (histogram.values) |value| {
        const bin = if (span > 0) @min(rows - 1, @as(u8, @intFromFloat(
            (@as(f128, value) - low) / span * @as(f128, @floatFromInt(rows)),
        ))) else 0;
        counts[bin] += 1;
        limit = @max(limit, counts[bin]);
    }
    for (counts[0..rows], 0..) |count, index| {
        const start: f64 = @floatCast(@as(f128, low) + span *
            @as(f128, @floatFromInt(index)) / @as(f128, @floatFromInt(rows)));
        var tick: [plot.LABEL_BYTES_MAX]u8 = undefined;
        const title = number(start, &tick);
        try cell_bar(ctx, title, @floatFromInt(count), @floatFromInt(limit), columns, .accent);
    }
}

fn cell_pie(ctx: *Context, spec: rich_block.ChartSpec) titan.context.Error!void {
    const points = spec.series[0].points;
    std.debug.assert(points.len <= rich_block.POINTS_PER_SERIES_MAX);
    var total: f128 = 0;
    for (points) |point| total += @max(0, point.y);
    for (points[0..@min(points.len, CELL_DATA_ROWS_MAX)], 0..) |point, index| {
        var name: [plot.LABEL_BYTES_MAX]u8 = undefined;
        var value: [plot.LABEL_BYTES_MAX]u8 = undefined;
        var text: [rich_block.CELL_BYTES_MAX + plot.LABEL_BYTES_MAX + 32]u8 = undefined;
        const part: f64 = if (total > 0) @floatCast(100 * @max(0, point.y) / total) else 0;
        const line = std.mem.print(&text, "{s}  {s}  {d:.1}%", .{
            axis_text(spec.x, point.x, &name), number(point.y, &value), part,
        }) catch unreachable;
        try cell_text(ctx, line, chart.palette[index]);
    }
}

fn cell_heatmap(ctx: *Context, spec: rich_block.ChartSpec, columns: u16) titan.context.Error!void {
    const values = spec.heatmap.?.values;
    const width = spec.x.categories.len;
    const rows = spec.y.categories.len;
    std.debug.assert(width <= rich_block.HEATMAP_SIDE_MAX and rows <= rich_block.HEATMAP_SIDE_MAX);
    std.debug.assert(values.len == width * rows);
    if (width == 0 or rows == 0) return;
    const span = heat_range(values);
    const scale: plot.Scale = .{ .linear = span };
    const shown_rows = @min(rows, CELL_DATA_ROWS_MAX);
    const shown_columns = @min(width, columns);
    for (0..shown_rows) |row| {
        var bytes: [3 * rich_block.HEATMAP_SIDE_MAX]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        const base = (rows - 1 - row * rows / shown_rows) * width;
        for (0..shown_columns) |column| {
            const value = values[base + column * width / shown_columns] orelse {
                writer.writeByte(' ') catch unreachable;
                continue;
            };
            const part = scale.unit_part(value) catch unreachable;
            const shades = [_]u21{ 0x2591, 0x2592, 0x2593, 0x2588 };
            write_codepoint(&writer, shades[@as(u8, @intFromFloat(@round(3 * part)))]);
        }
        try cell_text(ctx, writer.buffered(), .accent);
    }
    if (span.start > span.end) return;
    var low: [plot.LABEL_BYTES_MAX]u8 = undefined;
    var high: [plot.LABEL_BYTES_MAX]u8 = undefined;
    var range: [2 * plot.LABEL_BYTES_MAX + 16]u8 = undefined;
    const label = std.mem.print(&range, "{s} ░▒▓█ {s}", .{
        number(span.start, &low), number(span.end, &high),
    }) catch unreachable;
    try cell_text(ctx, label, .muted);
}

pub const EXPORT_NUMBER_MAX = 9999;
const EXPORT_NAMES_MAX = 65536;
const SESSION_BYTES_MAX = 128;
pub const EXPORT_NAME_BYTES_MAX = SESSION_BYTES_MAX + "-9999.png".len;
pub const ExportNameError = error{ InvalidSession, TooManyNames, ExportsFull };

/// Numbers already in use, or already offered to an exclusive writer.
pub const ExportNumbers = struct {
    taken: std.bit_set.Static(EXPORT_NUMBER_MAX + 1) = .empty,

    pub fn next_export_name(
        numbers: *ExportNumbers,
        session: []const u8,
        buffer: *[EXPORT_NAME_BYTES_MAX]u8,
    ) ExportNameError![]const u8 {
        try validate_session(session);
        numbers.taken.set(0);
        const index = numbers.taken.complement().findFirstSet() orelse return error.ExportsFull;
        numbers.taken.set(index);
        return std.mem.print(buffer, "{s}-{d}.png", .{ session, index }) catch unreachable;
    }
};

fn validate_session(session: []const u8) ExportNameError!void {
    if (session.len == 0 or session.len > SESSION_BYTES_MAX) return error.InvalidSession;
    for (session) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') {
            return error.InvalidSession;
        }
    }
}

/// Find the first unused `<session>-<n>.png` basename. A writer must still create it exclusively.
pub fn next_export_name(
    session: []const u8,
    existing: []const []const u8,
    buffer: *[EXPORT_NAME_BYTES_MAX]u8,
) ExportNameError![]const u8 {
    try validate_session(session);
    if (existing.len > EXPORT_NAMES_MAX) return error.TooManyNames;
    var numbers: ExportNumbers = .{};
    for (existing) |name| {
        if (name.len <= session.len + "-.png".len or name.len > session.len + "-9999.png".len) {
            continue;
        }
        if (!std.mem.startsWith(u8, name, session) or name[session.len] != '-') continue;
        if (!std.mem.endsWith(u8, name, ".png")) continue;
        const digits = name[session.len + 1 .. name.len - ".png".len];
        if (digits[0] == '0') continue;
        const index = std.fmt.parseInt(u16, digits, 10) catch continue;
        if (index > EXPORT_NUMBER_MAX) continue;
        var padded: [4]u8 = undefined;
        const decimal = std.mem.print(&padded, "{d}", .{index}) catch unreachable;
        if (std.mem.eql(u8, digits, decimal)) numbers.taken.set(index);
    }
    return numbers.next_export_name(session, buffer);
}

fn draw_table(
    ctx: *Context,
    spec: rich_block.TableSpec,
    width: f32,
) titan.context.Error!?WheelTarget {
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
    return if (table.virtual) .{
        .id = table.id,
        .kind = .table,
        .can_up = table.first > 0,
        .can_down = table.end < spec.row_count,
    } else null;
}
