const std = @import("std");
const plot = @import("plot.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const approx = std.testing.expectApproxEqAbs;

test "ymui plot: scales map and invert a reversed range" {
    const range: plot.Span = .{ .start = 100, .end = 0 };
    const linear: plot.Scale = .{ .linear = .{ .start = -10, .end = 30 } };
    try equal(75, try linear.map(0, range));
    try equal(0, try linear.inverse(75, range));
    const log: plot.Scale = .{ .log = .{ .start = 1, .end = 1000 } };
    try approx(@as(f64, 100.0 / 3.0), try log.map(100, range), 1e-12);
    try approx(@as(f64, 100), try log.inverse(100.0 / 3.0, range), 1e-12);
    const time: plot.Scale = .{ .time = .{ .start = 1700000000, .end = 1700000060 } };
    try equal(50, try time.map(1700000030, range));
    try equal(1700000030, try time.inverse(50, range));
    const category: plot.Scale = .{ .category = &.{ "one", "two" } };
    try equal(25, try category.map(1, range));
    try equal(1, try category.inverse(25, range));
}

test "ymui plot: point scales put endpoints on the range edges" {
    const range: plot.Span = .{ .start = 80, .end = 0 };
    const scale: plot.Scale = .{ .point = &.{ "one", "two", "three" } };
    try equal(80, try scale.map(0, range));
    try equal(40, try scale.map(1, range));
    try equal(0, try scale.map(2, range));
    try equal(1.5, try scale.inverse(20, range));
    const ticks = try scale.ticks(2);
    try std.testing.expectEqualSlices(f64, &.{ 0, 2 }, ticks.slice());
    var buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("three", try scale.label(2, .second, &buffer));
    try std.testing.expectError(error.InvalidValue, scale.label(1.5, .second, &buffer));
    const singleton: plot.Scale = .{ .point = &.{"only"} };
    try equal(40, try singleton.map(0, range));
    const empty: plot.Scale = .{ .point = &.{} };
    try equal(0, (try empty.ticks(3)).len);
}

test "ymui plot: ordinal outputs repeat and unknown keys use the fallback" {
    const scale: plot.Ordinal(u8) = .{ .category_count = 5, .outputs = &.{ 4, 9 } };
    try equal(4, scale.map(@as(plot.CategoryIndex, @fromBackingInt(0))).?);
    try equal(9, scale.map(@as(plot.CategoryIndex, @fromBackingInt(3))).?);
    try equal(4, scale.map(@as(plot.CategoryIndex, @fromBackingInt(4))).?);
    try equal(null, scale.map(@as(plot.CategoryIndex, @fromBackingInt(5))));
    var custom = scale;
    custom.unknown = 2;
    try equal(2, custom.map(@as(plot.CategoryIndex, @fromBackingInt(5))).?);
    try equal(2, custom.map(null).?);
    custom.outputs = &.{};
    try equal(null, custom.map(@as(plot.CategoryIndex, @fromBackingInt(0))));
}

test "ymui plot: zero spans and single points use a midpoint or one tick" {
    const scale: plot.Scale = .{ .linear = .{ .start = -4, .end = -4 } };
    try equal(10, try scale.map(-4, .{ .start = 0, .end = 20 }));
    try equal(-4, try scale.inverse(10, .{ .start = 0, .end = 20 }));
    const ticks = try scale.ticks(12);
    try std.testing.expectEqualSlices(f64, &.{-4}, ticks.slice());
    const other: plot.Scale = .{ .linear = .{ .start = -10, .end = 10 } };
    try equal(0, try other.inverse(5, .{ .start = 5, .end = 5 }));
    const one = try other.ticks(1);
    try std.testing.expectEqualSlices(f64, &.{0}, one.slice());
}

test "ymui plot: nice steps and finite ticks cover negative and extreme ranges" {
    for ([_]f64{ 1, 2, 5 }) |step| {
        const scale: plot.Scale = .{ .linear = .{ .start = -3 * step, .end = 0 } };
        const ticks = try scale.ticks(4);
        try std.testing.expectEqualSlices(f64, &.{ -3 * step, -2 * step, -step, 0 }, ticks.slice());
    }
    const huge = std.math.floatMax(f64);
    const tiny = std.math.floatTrueMin(f64);
    for ([_]plot.Span{
        .{ .start = -huge, .end = huge },
        .{ .start = tiny, .end = tiny * 10 },
        .{ .start = 1e-240, .end = 1e-239 },
        .{ .start = huge * 0.99, .end = huge },
    }) |span| {
        const scale: plot.Scale = .{ .linear = span };
        try equal(span.end, try scale.inverse(100, .{ .start = 0, .end = 100 }));
        const ticks = try scale.ticks(255);
        try expect(ticks.len > 0 and ticks.len <= plot.TICKS_MAX);
        for (ticks.slice(), 0..) |tick, i| {
            try expect(tick >= span.start and tick <= span.end);
            if (i > 0) try expect(tick > ticks.values[i - 1]);
        }
    }
}

test "ymui plot: logarithms use decades and reject nonpositive inputs" {
    const log: plot.Scale = .{ .log = .{ .start = 0.1, .end = 100 } };
    const ticks = try log.ticks(12);
    try std.testing.expectEqualSlices(f64, &.{ 0.1, 1, 10, 100 }, ticks.slice());
    const range: plot.Span = .{ .start = 0, .end = 1 };
    try std.testing.expectError(error.InvalidValue, log.map(0, range));
    try std.testing.expectError(error.InvalidValue, log.map(-1, range));
    const bad: plot.Scale = .{ .log = .{ .start = 0, .end = 1 } };
    try std.testing.expectError(error.InvalidDomain, bad.ticks(4));
    const negative: plot.Scale = .{ .log = .{ .start = -1, .end = 1 } };
    try std.testing.expectError(error.InvalidDomain, negative.inverse(1, range));
}

test "ymui plot: UTC ticks choose calendar units and format into bounded storage" {
    const day = 86400;
    const cases = [_]struct { span: f64, unit: plot.TimeUnit, first: []const u8 }{
        .{ .span = 6, .unit = .second, .first = "00:00:00" },
        .{ .span = 180, .unit = .minute, .first = "00:00" },
        .{ .span = 3 * 3600, .unit = .hour, .first = "00:00" },
        .{ .span = 3 * day, .unit = .day, .first = "1970-01-01" },
        .{ .span = 21 * day, .unit = .week, .first = "1970-01-05" },
        .{ .span = 84 * day, .unit = .month, .first = "1970-01" },
        .{ .span = 730 * day, .unit = .year, .first = "1970" },
    };
    var buffer: [plot.LABEL_BYTES_MAX]u8 = undefined;
    for (cases) |case| {
        const scale: plot.Scale = .{ .time = .{ .start = 0, .end = case.span } };
        const ticks = try scale.ticks(4);
        try equal(case.unit, ticks.unit);
        const label = try scale.label(ticks.values[0], ticks.unit, &buffer);
        try std.testing.expectEqualStrings(case.first, label);
        try std.testing.expectError(error.NoSpaceLeft, scale.label(0, ticks.unit, buffer[0..2]));
    }
    const time: plot.Scale = .{ .time = .{ .start = -1, .end = 951782400 } };
    try std.testing.expectEqualStrings("1969-12-31", try time.label(-1, .day, &buffer));
    try std.testing.expectEqualStrings("2000-02-29", try time.label(951782400, .day, &buffer));
}
const Canvas = @import("ymui").Canvas;
const Context = @import("ymui").context.Context;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;

test "ymui plot: stack columns keep baseline order and bound their input" {
    var stack: plot.Stack = .{};
    try equal(plot.Span{ .start = 0, .end = 2 }, try stack.push(2));
    try equal(plot.Span{ .start = 2, .end = -1 }, try stack.push(-3));
    try equal(plot.Span{ .start = -1, .end = -1 }, try stack.push(null));
    stack = .{ .mode = .diverging };
    try equal(plot.Span{ .start = 0, .end = -3 }, try stack.push(-3));
    try equal(plot.Span{ .start = 0, .end = 5 }, try stack.push(5));
    try equal(plot.Span{ .start = -3, .end = -5 }, try stack.push(-2));
    try equal(plot.Span{ .start = 5, .end = 5 }, try stack.push(null));
    try std.testing.expectError(error.InvalidValue, stack.push(std.math.nan(f64)));
    for (4..plot.Stack.SERIES_MAX) |_| _ = try stack.push(0);
    try std.testing.expectError(error.TooManySeries, stack.push(0));
    stack = .{};
    const largest = std.math.floatMax(f64);
    _ = try stack.push(largest);
    try equal(plot.Span{ .start = largest, .end = largest }, try stack.push(largest));
}

const ArcScreen = struct {
    arc: plot.Arc,

    pub fn run(screen: *ArcScreen, ctx: *Context) Canvas.Error!void {
        const canvas = try Canvas.canvas_begin(ctx, @src(), .{ .height = .{ .fixed = 20 } });
        defer Canvas.canvas_end(ctx);
        if (canvas.rect() == null) return;
        try screen.arc.draw(canvas, .{ .fill = .success });
    }
};

test "ymui plot: filled ring sectors have centroids, angular bounds, and padding" {
    var screen: ArcScreen = .{ .arc = .{
        .center = .{ .x = 10, .y = 10 },
        .outer_radius = 8,
        .inner_radius = 4,
        .sweep = std.math.pi,
        .pad = 0.5,
    } };
    const center = try screen.arc.centroid();
    try approx(@as(f32, 16), center.x, 1e-5);
    try approx(@as(f32, 10), center.y, 1e-5);
    try expect(screen.arc.contains(center));
    try expect(!screen.arc.contains(screen.arc.center));
    try expect(!screen.arc.contains(.{ .x = 4, .y = 10 }));
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, .cells(40, 24));
    defer testing.deinit();
    _ = try testing.settle(ctx, &screen);
    const renderer = @import("ymui").renderer;
    const frame = try renderer.run_frame(ctx, &testing, &screen);
    const points = frame.points(frame.shapes[0].points);
    try equal(30, points.len);
    try expect(points[0].x > 0);
    try equal(.success, frame.shapes[0].paint.fill);
    screen.arc.inner_radius = 0;
    const full_sector = try renderer.run_frame(ctx, &testing, &screen);
    try equal(16, full_sector.shapes[0].points.len);
    screen.arc.sweep = screen.arc.pad;
    const empty = try renderer.run_frame(ctx, &testing, &screen);
    try equal(0, empty.shapes.len);
    screen.arc.inner_radius = 9;
    try std.testing.expectError(error.InvalidGeometry, screen.arc.centroid());
}

const LayoutScreen = struct {
    area: Canvas.Rect = .{},
    outer: Canvas.Rect = .{},
    legend_rows: u8 = 0,

    pub fn run(screen: *LayoutScreen, ctx: *Context) plot.DrawError!void {
        const canvas = try Canvas.canvas_begin(ctx, @src(), .{
            .height = .{ .fixed = 12 * ctx.metrics.line },
        });
        defer Canvas.canvas_end(ctx);
        const box = canvas.rect() orelse return;
        const options: plot.LayoutOptions = .{
            .title = "A plot",
            .y = .{ .scale = .{ .log = .{ .start = 1, .end = 1000 } }, .name = "Count" },
            .x = .{ .scale = .{ .category = &.{ "Alpha", "Beta", "Gamma" } }, .name = "Group" },
            .legend = &.{
                .{ .name = "ABCDEFGHIJKLMNOPQRSTUVWXYZ", .color = .accent },
                .{ .name = "abcdefghijklmnopqrstuvwx", .color = .danger },
                .{ .name = "Does not fit", .color = .warning },
                .{ .name = "Also omitted", .color = .success },
            },
        };
        const local: Canvas.Rect = .{ .width = box.width, .height = box.height };
        const layout = try plot.axis_layout(ctx, local, options);
        screen.area = layout.area;
        screen.outer = local;
        screen.legend_rows = layout.legend_rows;
        try layout.grid(canvas);
        try layout.labels(canvas, options);
    }
};

test "ymui plot: measured axes, dashed grid, title and bounded legend record in both units" {
    for ([_]Metrics{ .cells(40, 20), .pixels(.{ .width = 280, .height = 300 }, 1) }) |m| {
        const gpa = std.testing.allocator;
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, m);
        defer testing.deinit();
        var screen: LayoutScreen = .{};
        _ = try testing.settle(ctx, &screen);
        const measured = testing.measure_text(.small, "1000").width;
        try equal(measured + m.gap(.sm), screen.area.x);
        try equal(2 * m.line, screen.area.y);
        try equal(2, screen.legend_rows);
        try equal(screen.outer.height - 6 * m.line - m.gap(.sm), screen.area.height);
        const record = testing.recorded();
        for ([_][]const u8{ "dash=", "stroke=border", "A plot", "Alpha", "1000", "■" }) |needle| {
            try expect(std.mem.find(u8, record, needle) != null);
        }
        try expect(std.mem.find(u8, record, "Does not fit") == null);
    }
}
