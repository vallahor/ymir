const std = @import("std");
const chart = @import("chart.zig");
const Canvas = @import("ymui").Canvas;
const command = @import("ymui").command;
const context = @import("ymui").context;
const renderer = @import("ymui").renderer;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const FRAMES = [_]Metrics{ .cells(40, 20), .pixels(.{ .width = 400, .height = 300 }, 1) };
const SERIES: []const chart.Series = &.{
    .{ .name = "Apples", .y = &.{ 1, 3, 2 } },
    .{ .name = "Pears", .y = &.{ 2, 4, 1 } },
};
const PIE: chart.Series = .{ .y = &.{ 5, 4, 1 } };

const Screen = struct {
    data: chart.Data,
    options: chart.Options = .{ .axes = false },
    result: chart.Result = .{},

    pub fn run(screen: *Screen, ctx: *context.Context) chart.Error!void {
        var options = screen.options;
        options.tag = "chart";
        screen.result = try chart.chart(ctx, @src(), screen.data, options);
    }
};

fn has(record: []const u8, bytes: []const u8) bool {
    return std.mem.find(u8, record, bytes) != null;
}

fn shape_commands(frame: command.Frame) usize {
    var count: usize = 0;
    for (frame.commands) |cmd| {
        if (cmd.kind == .shape) count += 1;
    }
    return count;
}

test "ymui chart: all kinds record the expected marks and clip in cells and pixels" {
    const cases = [_]struct {
        screen: Screen,
        count: usize,
        kind: command.ShapeKind,
        first_points: usize,
    }{
        .{
            .screen = .{ .data = .{ .line = SERIES } },
            .count = 2,
            .kind = .polyline,
            .first_points = 3,
        },
        .{
            .screen = .{
                .data = .{ .line = SERIES },
                .options = .{ .axes = false, .smooth = true },
            },
            .count = 2,
            .kind = .polyline,
            .first_points = 9,
        },
        .{
            .screen = .{ .data = .{ .area = SERIES } },
            .count = 2,
            .kind = .polygon,
            .first_points = 6,
        },
        .{
            .screen = .{
                .data = .{ .area = SERIES },
                .options = .{ .axes = false, .stacked = true },
            },
            .count = 2,
            .kind = .polygon,
            .first_points = 6,
        },
        .{
            .screen = .{ .data = .{ .bar = SERIES } },
            .count = 6,
            .kind = .polygon,
            .first_points = 4,
        },
        .{ .screen = .{ .data = .{ .bar = SERIES }, .options = .{
            .axes = false,
            .orientation = .horizontal,
            .stacked = true,
        } }, .count = 6, .kind = .polygon, .first_points = 4 },
        .{
            .screen = .{ .data = .{ .scatter = SERIES } },
            .count = 6,
            .kind = .circle,
            .first_points = 0,
        },
        .{ .screen = .{ .data = .{ .scatter = SERIES }, .options = .{
            .axes = false,
            .point_mark = .square,
        } }, .count = 6, .kind = .polygon, .first_points = 4 },
        .{ .screen = .{ .data = .{ .scatter = SERIES }, .options = .{
            .axes = false,
            .point_mark = .triangle,
        } }, .count = 6, .kind = .polygon, .first_points = 3 },
        .{
            .screen = .{ .data = .{ .pie = PIE } },
            .count = 3,
            .kind = .polygon,
            .first_points = 18,
        },
        .{
            .screen = .{ .data = .{ .donut = PIE } },
            .count = 3,
            .kind = .polygon,
            .first_points = 34,
        },
        .{
            .screen = .{ .data = .{ .sparkline = SERIES } },
            .count = 2,
            .kind = .polyline,
            .first_points = 3,
        },
        .{
            .screen = .{ .data = .{ .histogram = .{ .values = &.{ 0, 0.4, 2, 3 } } } },
            .count = 2,
            .kind = .polygon,
            .first_points = 4,
        },
        .{ .screen = .{ .data = .{ .histogram = .{
            .values = &.{ -5, 0, 1, 3 },
            .edges = &.{ 0, 1, 3 },
        } } }, .count = 2, .kind = .polygon, .first_points = 4 },
        .{ .screen = .{ .data = .{ .heatmap = .{
            .columns = 2,
            .rows = 2,
            .values = &.{ 0, 1, 2, 4 },
        } } }, .count = 3, .kind = .polygon, .first_points = 4 },
    };
    for (FRAMES) |m| {
        for (cases) |case| {
            const ctx = try context.Context.create(gpa, .{});
            defer ctx.destroy(gpa);
            var testing: Testing = .init(gpa, m);
            defer testing.deinit();
            var screen = case.screen;
            _ = try testing.settle(ctx, &screen);
            const frame = try renderer.run_frame(ctx, &testing, &screen);
            try equal(case.count, shape_commands(frame));
            const area = screen.result.area;
            const owner = ctx.box_of(ctx.find_tag("chart").?).?;
            try expect(area.width > 0 and area.height > 0);
            try expect(area.width <= owner.width and area.height <= owner.height);
            try expect(has(testing.recorded(), "scissor_start"));
            for (frame.commands) |cmd| {
                if (cmd.kind != .shape) continue;
                const shape = frame.shape(cmd.kind.shape);
                try equal(case.kind, shape.kind);
                const r: f32 = 3.01; // The pen and scatter markers can overlap the plot clip.
                try expect(cmd.box.x >= owner.x + area.x - r);
                try expect(cmd.box.y >= owner.y + area.y - r);
                try expect(cmd.box.x + cmd.box.width <= owner.x + area.x + area.width + r);
                try expect(cmd.box.y + cmd.box.height <= owner.y + area.y + area.height + r);
            }
            if (case.first_points != 0) try equal(case.first_points, frame.shapes[0].points.len);
            if (screen.data == .area) {
                try equal(screen.options.area_alpha, frame.shapes[0].paint.alpha);
            }
            if (screen.data == .sparkline) try equal(2 * m.line, area.height);
            if (screen.data == .heatmap) {
                try equal(0.25, frame.shapes[0].paint.alpha);
                try equal(0.5, frame.shapes[1].paint.alpha);
                try equal(1, frame.shapes[2].paint.alpha);
            }
        }
    }
}

test "ymui chart: ordinal colors style marks and legend swatches" {
    const series: []const chart.Series = &.{
        .{ .name = "First", .y = &.{ 1, 2, 3 }, .category = @fromBackingInt(2) },
        .{ .name = "Second", .y = &.{ 3, 2, 1 }, .category = @fromBackingInt(1) },
        .{ .name = "Unknown", .y = &.{ 2, 3, 2 } },
    };
    const cases = [_]chart.Data{
        .{ .line = series },
        .{ .radar = .{ .axes = &.{ "A", "B", "C" }, .series = series, .maximum = 3 } },
    };
    for (cases, FRAMES) |data, metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        var screen: Screen = .{ .data = data, .options = .{
            .axes = false,
            .legend = .show,
            .series_colors = .{
                .category_count = 3,
                .outputs = &.{ .danger, .success },
                .unknown = .muted,
            },
        } };
        _ = try testing.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &testing, &screen);
        try equal(3, shape_commands(frame));
        for (frame.shapes[0..3], [_]command.ColorToken{ .danger, .success, .muted }) |mark, color| {
            try equal(color, mark.paint.stroke);
            if (data == .radar) try equal(color, mark.paint.fill);
        }
        const record = testing.recorded();
        try expect(has(record, "color=danger \"■\""));
        try expect(has(record, "color=success \"■\""));
        try expect(has(record, "color=muted \"■\""));
    }
}

test "ymui chart: hover breaks ties by y, and one tab stop steps points in x order" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, FRAMES[1]);
    defer testing.deinit();
    testing.frame_ms = 0;
    var screen: Screen = .{ .data = .{ .line = SERIES }, .options = .{
        .title = "Fruit shipments",
        .legend = .show,
    } };
    _ = try testing.settle(ctx, &screen);
    const area = screen.result.area;
    const id = ctx.find_tag("chart").?;
    const owner = ctx.box_of(id).?;
    try testing.push(.{ .motion = .{ .position = .{
        .x = owner.x + area.x + area.width / 2 - 0.1,
        .y = owner.y + area.y + 1,
    } } });
    const hovered = try renderer.run_frame(ctx, &testing, &screen);
    try equal(chart.Hit{ .series = 1, .point = 1 }, screen.result.hovered.?);
    try equal(500, hovered.wake_at_ms.?);
    testing.clock_ms = 500;
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try expect(has(testing.recorded(), "Pears: 4"));
    try expect(has(testing.recorded(), "stroke=focus"));
    try testing.press_key(.tab, .{});
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equal(id, ctx.focus);
    try testing.press_key(.right, .{});
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equal(chart.Hit{ .series = 1, .point = 2 }, screen.result.hovered.?);
    try testing.press_key(.left, .{});
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equal(chart.Hit{ .series = 1, .point = 1 }, screen.result.hovered.?);
    try testing.push(.{ .motion = .{ .position = .{ .x = owner.x + 2, .y = owner.y } } });
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equal(null, screen.result.hovered);
    screen.options.disabled = true;
    try testing.move_to(ctx, "chart");
    try testing.press_key(.right, .{});
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try equal(null, screen.result.hovered);
    try expect(!has(testing.recorded(), "stroke=focus"));
}

test "ymui chart: decimation keeps both extrema and records points in screen x order" {
    var values: [chart.POINTS_PER_SERIES_MAX]f64 = @splat(0);
    values[100] = 20;
    values[101] = -20;
    const series: [chart.SERIES_MAX]chart.Series = @splat(.{ .y = &values });
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, FRAMES[0]);
    defer testing.deinit();
    var screen: Screen = .{ .data = .{ .line = &series } };
    _ = try testing.settle(ctx, &screen);
    const frame = try renderer.run_frame(ctx, &testing, &screen);
    try equal(chart.SERIES_MAX, shape_commands(frame));
    try expect(frame.shape_points.len <= Canvas.POINTS_MAX);
    for (frame.commands) |cmd| {
        if (cmd.kind != .shape) continue;
        const points = frame.points(frame.shape(cmd.kind.shape).points);
        try expect(points.len <= 2 * 40);
        var low = std.math.inf(f32);
        var high = -low;
        for (points, 0..) |point, i| {
            low = @min(low, point.y);
            high = @max(high, point.y);
            if (i > 0) try expect(points[i - 1].x <= point.x);
        }
        try std.testing.expectApproxEqAbs(screen.result.area.height, high - low, 0.001);
    }
}

test "ymui chart: a full heatmap keeps tiles beyond the first canvas" {
    var values: [chart.SIDE_MAX * chart.SIDE_MAX]f64 = @splat(1);
    values[0] = 0;
    values[values.len - 1] = 0.5;
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, FRAMES[1]);
    defer testing.deinit();
    var screen: Screen = .{ .data = .{ .heatmap = .{
        .columns = chart.SIDE_MAX,
        .rows = chart.SIDE_MAX,
        .values = &values,
    } } };
    _ = try testing.settle(ctx, &screen);
    const frame = try renderer.run_frame(ctx, &testing, &screen);
    try equal(values.len - 1, shape_commands(frame));
    const area = screen.result.area;
    const owner = ctx.box_of(ctx.find_tag("chart").?).?;
    var found_corner = false;
    for (frame.commands) |cmd| {
        if (cmd.kind != .shape) continue;
        const shape = frame.shape(cmd.kind.shape);
        if (shape.paint.alpha != 0.5) continue;
        found_corner = true;
        try std.testing.expectApproxEqAbs(owner.y + area.y, cmd.box.y, 0.001);
        try std.testing.expectApproxEqAbs(
            owner.x + area.x + area.width,
            cmd.box.x + cmd.box.width,
            0.001,
        );
    }
    try expect(found_corner);
}

const RADAR: chart.Radar = .{
    .axes = &.{ "Speed", "Range", "Cost" },
    .series = &.{.{ .name = "Plan", .y = &.{ 1, 0.5, 0.75 } }},
};
const CANDLES: []const chart.Candle = &.{
    .{ .x = 1, .open = 2, .high = 5, .low = 1, .close = 4 },
    .{ .x = 2, .open = 4, .high = 5, .low = 1, .close = 2 },
};
const FLOW: chart.Sankey = .{
    .nodes = &.{ .{ .name = "In", .column = 0 }, .{ .name = "Out", .column = 1 } },
    .links = &.{.{ .source = @fromBackingInt(0), .target = @fromBackingInt(1), .value = 3 }},
};

fn move_in_plot(ctx: *context.Context, testing: *Testing, screen: *Screen, at: Canvas.Point) !void {
    const owner = ctx.box_of(ctx.find_tag("chart").?).?;
    const area = screen.result.area;
    try testing.push(.{ .motion = .{ .position = .{
        .x = owner.x + area.x + area.width * at.x,
        .y = owner.y + area.y + area.height * at.y,
    } } });
    _ = try renderer.run_frame(ctx, testing, screen);
}

test "ymui chart: radar records axes and reports the nearest vertex" {
    for (FRAMES) |metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        testing.frame_ms = 0;
        var screen: Screen = .{ .data = .{ .radar = RADAR }, .options = .{} };
        _ = try testing.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &testing, &screen);
        try equal(5, shape_commands(frame));
        try equal(command.ShapeKind.polygon, frame.shapes[4].kind);
        try equal(3, frame.shapes[4].points.len);
        try expect(has(testing.recorded(), "Speed"));
        const area = screen.result.area;
        const y = 0.5 - 0.35 * @min(area.width, area.height) / area.height;
        try move_in_plot(ctx, &testing, &screen, .{ .x = 0.5, .y = y });
        try equal(chart.Hit{ .series = 0, .point = 0 }, screen.result.hovered.?);
        testing.clock_ms = 500;
        _ = try renderer.run_frame(ctx, &testing, &screen);
        try expect(has(testing.recorded(), "Plan / Speed: 1"));
        try move_in_plot(ctx, &testing, &screen, .{ .x = 0.99, .y = 0.01 });
        try equal(null, screen.result.hovered);
    }
}

test "ymui chart: candlesticks draw wicks and bodies and show OHLC values" {
    for (FRAMES) |metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        testing.frame_ms = 0;
        var screen: Screen = .{ .data = .{ .candlestick = CANDLES } };
        _ = try testing.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &testing, &screen);
        try equal(4, shape_commands(frame));
        try equal(command.ShapeKind.line, frame.shapes[0].kind);
        try equal(command.ShapeKind.polygon, frame.shapes[1].kind);
        try equal(command.ColorToken.success, frame.shapes[1].paint.fill);
        try equal(command.ColorToken.danger, frame.shapes[3].paint.fill);
        try move_in_plot(ctx, &testing, &screen, .{ .x = 0.25, .y = 0.5 });
        try equal(chart.Hit{ .series = 0, .point = 0 }, screen.result.hovered.?);
        testing.clock_ms = 500;
        _ = try renderer.run_frame(ctx, &testing, &screen);
        try expect(has(testing.recorded(), "O 2 H 5 L 1 C 4"));
        try move_in_plot(ctx, &testing, &screen, .{ .x = 0.5, .y = 0.5 });
        try equal(null, screen.result.hovered);
    }
}

test "ymui chart: sankey reports source link and node indices" {
    for (FRAMES) |metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        testing.frame_ms = 0;
        var screen: Screen = .{ .data = .{ .sankey = FLOW } };
        _ = try testing.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &testing, &screen);
        try equal(3, shape_commands(frame));
        try equal(command.ShapeKind.polygon, frame.shapes[0].kind);
        try expect(frame.shapes[0].points.len > 4);
        try move_in_plot(ctx, &testing, &screen, .{ .x = 0.5, .y = 0.5 });
        try equal(chart.Hit{ .series = 0, .point = 0 }, screen.result.hovered.?);
        testing.clock_ms = 500;
        _ = try renderer.run_frame(ctx, &testing, &screen);
        try expect(has(testing.recorded(), "In → Out: 3"));
        try move_in_plot(ctx, &testing, &screen, .{ .x = 0.75, .y = 0.5 });
        try equal(chart.Hit{ .series = 1, .point = 1 }, screen.result.hovered.?);
        try move_in_plot(ctx, &testing, &screen, .{ .x = 0.99, .y = 0.5 });
        try equal(null, screen.result.hovered);
    }
}

test "ymui chart: reject malformed radar, candle, and sankey data before layout" {
    const invalid_radar: []const chart.Series = &.{.{ .y = &.{ 1, 0 } }};
    const nan_radar: []const chart.Series = &.{.{ .y = &.{ 1, std.math.nan(f64), 0 } }};
    const bad_candles: []const chart.Candle = &.{
        .{ .x = 1, .open = 2, .high = 1, .low = 0, .close = 1 },
    };
    const cases = [_]chart.Data{
        .{ .radar = .{ .axes = RADAR.axes, .series = invalid_radar } },
        .{ .radar = .{ .axes = RADAR.axes, .series = nan_radar } },
        .{ .radar = .{ .axes = RADAR.axes, .series = RADAR.series, .maximum = 0.5 } },
        .{ .candlestick = bad_candles },
        .{ .candlestick = &.{ CANDLES[1], CANDLES[0] } },
        .{ .sankey = .{ .nodes = FLOW.nodes[0..1], .links = FLOW.links } },
        .{ .sankey = .{ .nodes = FLOW.nodes, .links = &.{.{
            .source = @fromBackingInt(1),
            .target = @fromBackingInt(0),
            .value = 3,
        }} } },
        .{ .sankey = .{ .nodes = FLOW.nodes, .links = &.{.{
            .source = @fromBackingInt(0),
            .target = @fromBackingInt(1),
            .value = std.math.inf(f64),
        }} } },
    };
    for (cases) |data| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, FRAMES[0]);
        defer testing.deinit();
        var screen: Screen = .{ .data = data };
        try std.testing.expectError(error.InvalidData, renderer.run_frame(ctx, &testing, &screen));
    }
}

test "ymui chart: empty charts describe themselves and take no focus" {
    for (FRAMES) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, m);
        defer testing.deinit();
        var screen: Screen = .{ .data = .{ .line = &.{.{ .y = &.{} }} } };
        _ = try testing.settle(ctx, &screen);
        try testing.press_key(.tab, .{});
        const frame = try renderer.run_frame(ctx, &testing, &screen);
        try expect(has(testing.recorded(), "No data"));
        try equal(0, shape_commands(frame));
        try equal(null, screen.result.hovered);
        const id = ctx.find_tag("chart").?;
        try expect(ctx.focus != id);
        for (frame.data) |data| {
            if (data.id != id) continue;
            try equal(command.Semantic.image, data.semantic);
            try expect(has(frame.bytes(data.label), "1 series; No data"));
            break;
        } else return error.MissingChartSemantics;
    }
}

test "ymui chart: smooth area interpolates curves, clamps baseline, and supports multi-series" {
    const spiky: []const chart.Series = &.{
        .{ .name = "Alpha", .y = &.{ 0, 5, 0, 3, 0 } },
        .{ .name = "Beta", .y = &.{ 2, 0, 4, 0, 1 } },
    };
    for ([_]bool{ false, true }) |stacked| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, FRAMES[1]);
        defer testing.deinit();
        var screen: Screen = .{
            .data = .{ .area = spiky },
            .options = .{ .axes = false, .smooth = true, .stacked = stacked },
        };
        _ = try testing.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &testing, &screen);
        try equal(@as(usize, 2), shape_commands(frame));
        const edge_count: usize = 4 * spiky[0].y.len - 3;
        for (frame.shapes) |shape| {
            try equal(command.ShapeKind.polygon, shape.kind);
            try equal(edge_count * 2, shape.points.len);
            const p_end = shape.points.start + shape.points.len;
            const pts = frame.shape_points[shape.points.start..p_end];
            // Top edge stays on or above the baseline in screen coordinates (y down).
            for (0..edge_count) |i| {
                const top = pts[i];
                const base = pts[2 * edge_count - 1 - i];
                try expect(top.y <= base.y + 0.001);
                if (i > 0) try expect(top.x >= pts[i - 1].x - 0.001);
            }
        }
        if (stacked) {
            const first = frame.shapes[0];
            const second = frame.shapes[1];
            const pts0 = frame.shape_points[first.points.start..][0..first.points.len];
            const pts1 = frame.shape_points[second.points.start..][0..second.points.len];
            // Stacked second series bottom edge tracks first series smooth top edge cleanly.
            for (0..edge_count) |i| {
                const top0 = pts0[i];
                const base1 = pts1[2 * edge_count - 1 - i];
                try expect(@abs(top0.x - base1.x) < 0.01);
                try expect(@abs(top0.y - base1.y) < 0.01);
            }
        }
    }

    // Budget decimation stays within Canvas.POINTS_MAX when all SERIES_MAX smooth areas are dense.
    var dense_y: [chart.POINTS_PER_SERIES_MAX]f64 = undefined;
    for (&dense_y, 0..) |*v, i| v.* = @floatFromInt(i % 7);
    const dense_series: [chart.SERIES_MAX]chart.Series = @splat(.{ .y = &dense_y });
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, FRAMES[1]);
    defer testing.deinit();
    var dense_screen: Screen = .{
        .data = .{ .area = &dense_series },
        .options = .{ .axes = false, .smooth = true, .stacked = true },
    };
    _ = try testing.settle(ctx, &dense_screen);
    const dense_frame = try renderer.run_frame(ctx, &testing, &dense_screen);
    try equal(@as(usize, chart.SERIES_MAX), shape_commands(dense_frame));
    try expect(dense_frame.shape_points.len <= Canvas.POINTS_MAX);
}

test "ymui chart: single-point area renders dot markers and custom USD/compact ticks" {
    const single: []const chart.Series = &.{
        .{ .name = "Alpha", .y = &.{0.75} },
    };
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, FRAMES[1]);
    defer testing.deinit();
    var screen: Screen = .{
        .data = .{ .area = single },
        .options = .{
            .axes = true,
            .x_scale = .{ .point = &.{"DEC 8"} },
            .y_scale = .{ .linear = .{ .start = 0, .end = 1 } },
            .x_ticks = 1,
            .y_ticks = 3,
            .y_tick_format = .usd,
            .grid_lines = .horizontal,
            .smooth = true,
            .area_alpha = 0.16,
            .area_stroke = true,
            .legend = .hide,
        },
    };
    _ = try testing.settle(ctx, &screen);
    const frame = try renderer.run_frame(ctx, &testing, &screen);
    var circles: usize = 0;
    var polys: usize = 0;
    for (frame.commands) |cmd| {
        if (cmd.kind != .shape) continue;
        switch (frame.shape(cmd.kind.shape).kind) {
            .circle => circles += 1,
            .polygon => polys += 1,
            else => {},
        }
    }
    // Single-point area emits circular halo + dot, not a tall vertical rectangle.
    try equal(@as(usize, 2), circles);
    try equal(@as(usize, 0), polys);
    try expect(has(testing.recorded(), "$1.00"));
    try expect(has(testing.recorded(), "$0.50"));
    try expect(has(testing.recorded(), "DEC 8"));

    // Multi-point area with area_stroke emits fill polygon, top stroke, and compact ticks.
    const multi: []const chart.Series = &.{
        .{ .name = "Alpha", .y = &.{ 0, 500_000, 1_000_000 } },
    };
    var multi_screen: Screen = .{
        .data = .{ .area = multi },
        .options = .{
            .axes = true,
            .x_scale = .{ .point = &.{ "NOV 9", "NOV 24", "DEC 8" } },
            .y_scale = .{ .linear = .{ .start = 0, .end = 1_000_000 } },
            .x_ticks = 3,
            .y_ticks = 3,
            .y_tick_format = .compact,
            .grid_lines = .horizontal,
            .smooth = true,
            .area_alpha = 0.16,
            .area_stroke = true,
            .legend = .hide,
        },
    };
    _ = try testing.settle(ctx, &multi_screen);
    const multi_frame = try renderer.run_frame(ctx, &testing, &multi_screen);
    var fill_polys: usize = 0;
    var stroke_lines: usize = 0;
    for (multi_frame.commands) |cmd| {
        if (cmd.kind != .shape) continue;
        const s = multi_frame.shape(cmd.kind.shape);
        if (s.kind == .polygon) fill_polys += 1;
        if (s.kind == .polyline) stroke_lines += 1;
    }
    try equal(@as(usize, 1), fill_polys);
    try equal(@as(usize, 1), stroke_lines);
    try expect(has(testing.recorded(), "1M"));
    try expect(has(testing.recorded(), "500K"));
    try expect(has(testing.recorded(), "NOV 9"));
    try expect(has(testing.recorded(), "NOV 24"));
    try expect(has(testing.recorded(), "DEC 8"));
}
