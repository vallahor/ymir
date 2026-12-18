//! Scales and axes for plots in cells or logical pixels.
const std = @import("std");
const Canvas = @import("ymui").Canvas;
const Context = @import("ymui").context.Context;
const ColorToken = @import("ymui").command.ColorToken;
const TextRole = @import("ymui").metrics.TextRole;

pub const TICKS_MAX = 12;
pub const LABEL_BYTES_MAX = 64;
pub const Error = error{ InvalidDomain, InvalidValue, InvalidRange, NoSpaceLeft };

pub const Span = struct {
    start: f64,
    end: f64,

    fn finite(span: Span) bool {
        return std.math.isFinite(span.start) and std.math.isFinite(span.end);
    }
};

/// A filled sector or ring segment. Angles start at 12 o'clock and increase clockwise.
pub const Arc = struct {
    center: Canvas.Point,
    inner_radius: f32 = 0,
    outer_radius: f32,
    start: f32 = 0,
    sweep: f32,
    /// Remove this much angle from the outer edge. The inner gap uses the same arc length.
    pad: f32 = 0,

    const TURN: f32 = std.math.tau;
    const STEPS_MAX = 32;

    fn valid(arc: Arc) bool {
        return std.math.isFinite(arc.center.x) and std.math.isFinite(arc.center.y) and
            std.math.isFinite(arc.outer_radius) and arc.inner_radius >= 0 and
            arc.inner_radius <= arc.outer_radius and std.math.isFinite(arc.start) and
            arc.sweep >= 0 and arc.sweep <= TURN and arc.pad >= 0 and arc.pad <= TURN;
    }

    fn point(arc: Arc, radius: f32, angle: f32) Canvas.Point {
        return .{
            .x = arc.center.x + radius * @sin(angle),
            .y = arc.center.y - radius * @cos(angle),
        };
    }

    pub fn centroid(arc: Arc) error{InvalidGeometry}!Canvas.Point {
        if (!arc.valid()) return error.InvalidGeometry;
        const radius = arc.inner_radius + (arc.outer_radius - arc.inner_radius) / 2;
        return arc.point(radius, @mod(arc.start, TURN) + arc.sweep / 2);
    }

    /// Test the unpadded slice. Decorative gaps do not make hover targets smaller.
    pub fn contains(arc: Arc, position: Canvas.Point) bool {
        if (!arc.valid() or arc.outer_radius <= arc.inner_radius or arc.sweep == 0) return false;
        const x = @as(f64, position.x) - arc.center.x;
        const y = @as(f64, position.y) - arc.center.y;
        const radius = @sqrt(x * x + y * y);
        if (!(radius >= arc.inner_radius and radius <= arc.outer_radius)) return false;
        if (arc.inner_radius == 0 and radius == 0) return arc.sweep == TURN;
        const angle = std.math.atan2(@as(f32, @floatCast(x)), @as(f32, @floatCast(-y)));
        return @mod(angle - @mod(arc.start, TURN), TURN) < arc.sweep;
    }

    pub fn draw(arc: Arc, canvas: Canvas, options: Canvas.AreaOptions) Canvas.Error!void {
        if (!arc.valid()) return error.InvalidGeometry;
        if (arc.outer_radius == arc.inner_radius or arc.sweep <= arc.pad) return;
        const start = @mod(arc.start, TURN);
        const outer_sweep = arc.sweep - arc.pad;
        const pad_length = @as(f64, arc.pad) * arc.outer_radius;
        const inner_pad: f32 = if (arc.inner_radius > 0)
            @floatCast(@min(0.8 * arc.sweep, pad_length / arc.inner_radius))
        else
            0;
        const steps: usize = @intFromFloat(@max(2, @ceil(outer_sweep / TURN * STEPS_MAX)));
        const count = steps + 1;
        var points: [2 * (STEPS_MAX + 1)]Canvas.Point = undefined;
        const total = if (arc.inner_radius == 0) count + 1 else 2 * count;
        for (0..count) |index| {
            const offset: f32 = @floatFromInt(index);
            const scale: f32 = @floatFromInt(steps);
            const outer_angle = start + arc.pad / 2 + outer_sweep * offset / scale;
            points[index] = arc.point(arc.outer_radius, outer_angle);
            if (arc.inner_radius > 0) {
                const inner_offset = (arc.sweep - inner_pad) * offset / scale;
                const inner_angle = start + inner_pad / 2 + inner_offset;
                points[total - 1 - index] = arc.point(arc.inner_radius, inner_angle);
            }
        }
        if (arc.inner_radius == 0) points[count] = arc.center;
        try canvas.polygon(points[0..total], options);
    }
};

/// Accumulate the series for one column in input order. Missing values have zero height.
/// Reset at each new column. Diverging stacks keep positive and negative baselines separate.
pub const Stack = struct {
    pub const Mode = enum { cumulative, diverging };
    pub const SERIES_MAX = 8;
    pub const StackError = error{ InvalidValue, TooManySeries };

    mode: Mode = .cumulative,
    positive: f128 = 0,
    negative: f128 = 0,
    count: u8 = 0,

    pub fn push(stack: *Stack, sample: ?f64) StackError!Span {
        if (stack.count >= SERIES_MAX) return error.TooManySeries;
        const value = sample orelse 0;
        if (!std.math.isFinite(value)) return error.InvalidValue;
        const diverges = stack.mode == .diverging and value < 0;
        const base = if (diverges) &stack.negative else &stack.positive;
        const start = base.*;
        base.* += value;
        stack.count += 1;
        return .{ .start = saturated(start), .end = saturated(base.*) };
    }

    fn saturated(value: f128) f64 {
        const limit = std.math.floatMax(f64);
        return @floatCast(std.math.clamp(value, -limit, limit));
    }
};

/// Time values are UTC Unix seconds. Category and point values are zero-based indices.
/// Categories leave half a band at each end; points span both endpoints.
/// Inverse values are fractional.
pub const Scale = union(enum) {
    linear: Span,
    log: Span,
    time: Span,
    category: []const []const u8,
    point: []const []const u8,

    pub fn domain(scale: Scale) Error!Span {
        const span: Span = switch (scale) {
            .linear, .log, .time => |span| span,
            .category => |labels| .{ .start = -0.5, .end = number(labels.len) - 0.5 },
            .point => |labels| .{ .start = 0, .end = number(labels.len -| 1) },
        };
        if (!span.finite()) return error.InvalidDomain;
        if (scale == .log and @min(span.start, span.end) <= 0) return error.InvalidDomain;
        return span;
    }

    /// Map without clamping. A single-value domain maps to the range midpoint.
    pub fn map(scale: Scale, value: f64, range: Span) Error!f64 {
        const span = try scale.domain();
        if (!range.finite()) return error.InvalidRange;
        if (!std.math.isFinite(value)) return error.InvalidValue;
        if (scale == .log and value <= 0) return error.InvalidValue;
        const part = if (scale == .log)
            fraction(log_span(span), @log10(value))
        else
            fraction(span, value);
        return interpolate(range, part);
    }

    /// A clamped fraction of the domain, useful for drawing in a finite box.
    pub fn unit_part(scale: Scale, value: f64) Error!f64 {
        const span = try scale.domain();
        if (!std.math.isFinite(value)) return error.InvalidValue;
        if (scale == .log and value <= 0) return error.InvalidValue;
        const low = @min(span.start, span.end);
        const high = @max(span.start, span.end);
        const inside = std.math.clamp(value, low, high);
        return std.math.clamp(try scale.map(inside, .{ .start = 0, .end = 1 }), 0, 1);
    }

    /// A single-value range maps to the domain midpoint (geometric for log).
    pub fn inverse(scale: Scale, value: f64, range: Span) Error!f64 {
        const span = try scale.domain();
        if (!range.finite()) return error.InvalidRange;
        if (!std.math.isFinite(value)) return error.InvalidValue;
        const part = fraction(range, value);
        if (scale != .log) return interpolate(span, part);
        if (part == 0 or span.start == span.end) return span.start;
        if (part == 1) return span.end;
        const log_value = try interpolate(log_span(span), part);
        const result: f64 = @floatCast(power10(log_value));
        if (result <= 0 or !std.math.isFinite(result)) return error.InvalidValue;
        return result;
    }

    pub fn ticks(scale: Scale, count: u8) Error!Ticks {
        const wanted = std.math.clamp(count, 1, TICKS_MAX);
        const span = try scale.domain();
        const low = @min(span.start, span.end);
        const high = @max(span.start, span.end);
        return switch (scale) {
            .linear => nice_ticks(low, high, wanted),
            .log => log_ticks(low, high, wanted),
            .time => time_ticks(low, high, wanted),
            .category, .point => |labels| category_ticks(labels.len, wanted),
        };
    }

    pub fn label(scale: Scale, tick: f64, unit: TimeUnit, buffer: []u8) Error![]const u8 {
        if (!std.math.isFinite(tick)) return error.InvalidValue;
        return switch (scale) {
            .category, .point => |labels| blk: {
                if (tick < 0 or tick >= number(labels.len)) return error.InvalidValue;
                if (@trunc(tick) != tick) return error.InvalidValue;
                const bytes = labels[@intFromFloat(tick)];
                if (bytes.len > buffer.len or bytes.len > LABEL_BYTES_MAX) return error.NoSpaceLeft;
                @memcpy(buffer[0..bytes.len], bytes);
                break :blk buffer[0..bytes.len];
            },
            .time => time_label(tick, unit, buffer),
            .linear, .log => number_label(tick, buffer),
        };
    }
};

pub const CategoryIndex = enum(u32) { _ };

/// Map known category indices to a repeating set of outputs, such as a palette.
/// Category labels are not keys; callers resolve them at the data boundary.
pub fn Ordinal(comptime Output: type) type {
    return struct {
        const Self = @This();
        category_count: u32,
        outputs: []const Output,
        unknown: ?Output = null,

        pub fn map(scale: Self, index: ?CategoryIndex) ?Output {
            const position = @backingInt(index orelse return scale.unknown);
            if (position >= scale.category_count) return scale.unknown;
            if (scale.outputs.len == 0) return null;
            return scale.outputs[position % scale.outputs.len];
        }
    };
}

pub const TimeUnit = enum { second, minute, hour, day, week, month, year };

pub const Ticks = struct {
    values: [TICKS_MAX]f64 = undefined,
    len: u8 = 0,
    unit: TimeUnit = .second,

    pub fn slice(ticks: *const Ticks) []const f64 {
        return ticks.values[0..ticks.len];
    }

    fn add(ticks: *Ticks, value: f64) void {
        std.debug.assert(ticks.len < TICKS_MAX);
        if (ticks.len != 0 and ticks.values[ticks.len - 1] >= value) return;
        ticks.values[ticks.len] = value;
        ticks.len += 1;
    }
};

fn number(value: usize) f64 {
    return @floatFromInt(value);
}

// Widen before subtracting. Opposite f64 extremes and subnormal intervals both fit.
fn fraction(span: Span, value: f64) f128 {
    if (span.start == span.end) return 0.5;
    return (@as(f128, value) - span.start) / (@as(f128, span.end) - span.start);
}

fn interpolate(span: Span, part: f128) Error!f64 {
    if (part == 0) return span.start;
    if (part == 1) return span.end;
    const value: f64 = @floatCast(@as(f128, span.start) + part *
        (@as(f128, span.end) - span.start));
    if (!std.math.isFinite(value)) return error.InvalidValue;
    return value;
}

fn log_span(span: Span) Span {
    return .{ .start = @log10(span.start), .end = @log10(span.end) };
}

fn decade(exponent: i32) f128 {
    std.debug.assert(@abs(exponent) <= 1024);
    var remaining = @abs(exponent);
    var result: f128 = 1;
    var base: f128 = 10;
    for (0..11) |_| {
        if (remaining == 0) break;
        if (remaining & 1 != 0) result *= base;
        remaining >>= 1;
        base *= base;
    }
    return if (exponent < 0) 1 / result else result;
}

fn power10(exponent: f64) f128 {
    if (exponent < -1024) return 0;
    if (exponent > 1024) return std.math.inf(f128);
    const whole = @floor(exponent);
    return decade(@intFromFloat(whole)) * @exp((exponent - whole) * @log(10.0));
}

fn nice_ticks(low: f64, high: f64, wanted: u8) Ticks {
    var result: Ticks = .{};
    if (low == high or wanted == 1) {
        result.add(interpolate(.{ .start = low, .end = high }, 0.5) catch unreachable);
        return result;
    }
    const raw = (@as(f128, high) - low) / number(wanted - 1);
    const clipped: f64 = @floatCast(std.math.clamp(
        raw,
        @as(f128, std.math.floatTrueMin(f64)),
        @as(f128, std.math.floatMax(f64)),
    ));
    var step = decade(@intFromFloat(@floor(@log10(clipped))));
    if (raw > step) step *= if (raw <= 2 * step) @as(f128, 2) else if (raw <= 5 * step) 5 else 10;
    const first = @floor(@as(f128, low) / step);
    for (0..wanted + 1) |i| {
        const value: f64 = @floatCast((first + number(i)) * step);
        if (value > high or result.len == wanted) break;
        if (value >= low) result.add(if (value == 0) 0 else value);
    }
    if (result.len == 0) result.add(low);
    return result;
}

fn log_ticks(low: f64, high: f64, wanted: u8) Ticks {
    var result: Ticks = .{};
    const first: i32 = @intFromFloat(@floor(@log10(low)));
    const last: i32 = @intFromFloat(@ceil(@log10(high)));
    const step = @max(1, @divCeil(last - first + 1, wanted));
    // Try the first decade separately: log10 and conversion can round at an exact decade.
    var exponent = first;
    if (@as(f64, @floatCast(decade(exponent))) < low) exponent += 1;
    for (0..wanted) |_| {
        const value: f64 = @floatCast(decade(exponent));
        if (value > high) break;
        if (value >= low) result.add(value);
        exponent += step;
    }
    if (result.len == 0) result.add(low);
    return result;
}

fn category_ticks(len: usize, wanted: u8) Ticks {
    var result: Ticks = .{};
    const count = @min(len, wanted);
    if (count == 1) result.add(number(len / 2));
    if (count < 2) return result;
    for (0..count) |i| {
        const index = @as(u128, i) * (len - 1) / (count - 1);
        result.add(@floatFromInt(index));
    }
    return result;
}

const DAY = 86400;
const TIME_LOW = -62135596800; // 0001-01-01
const TIME_HIGH = 253402300799; // 9999-12-31 23:59:59
const Interval = struct { seconds: i64, unit: TimeUnit };
const INTERVALS = [_]Interval{
    .{ .seconds = 1, .unit = .second },
    .{ .seconds = 2, .unit = .second },
    .{ .seconds = 5, .unit = .second },
    .{ .seconds = 10, .unit = .second },
    .{ .seconds = 15, .unit = .second },
    .{ .seconds = 30, .unit = .second },
    .{ .seconds = 60, .unit = .minute },
    .{ .seconds = 120, .unit = .minute },
    .{ .seconds = 300, .unit = .minute },
    .{ .seconds = 600, .unit = .minute },
    .{ .seconds = 900, .unit = .minute },
    .{ .seconds = 1800, .unit = .minute },
    .{ .seconds = 3600, .unit = .hour },
    .{ .seconds = 7200, .unit = .hour },
    .{ .seconds = 21600, .unit = .hour },
    .{ .seconds = 43200, .unit = .hour },
    .{ .seconds = DAY, .unit = .day },
    .{ .seconds = 2 * DAY, .unit = .day },
    .{ .seconds = 7 * DAY, .unit = .week },
    .{ .seconds = 14 * DAY, .unit = .week },
};

fn time_ticks(low: f64, high: f64, wanted: u8) Error!Ticks {
    if (low < TIME_LOW or high > TIME_HIGH) return error.InvalidDomain;
    const raw = (high - low) / number(@max(1, wanted - 1));
    for (INTERVALS) |interval| {
        const size: f64 = @floatFromInt(interval.seconds);
        if (raw > size) continue;
        // ISO weeks start on Monday, four days after the Unix epoch.
        const offset: f64 = if (interval.unit == .week) 4 * DAY else 0;
        const first = @ceil((low - offset) / size) * size + offset;
        var result: Ticks = .{ .unit = interval.unit };
        for (0..wanted) |i| {
            const tick = first + size * number(i);
            if (tick > high) break;
            result.add(tick);
        }
        if (result.len == 0) result.add(low);
        return result;
    }
    return calendar_ticks(low, high, raw, wanted);
}

fn calendar_ticks(low: f64, high: f64, raw: f64, wanted: u8) Ticks {
    const sizes = [_]i64{
        1, 2, 3, 6, 12, 24, 60, 120, 240, 600, 1200, 2400, 6000, 12000, 24000, 60000, 120000,
    };
    var step: i64 = sizes[sizes.len - 1];
    for (sizes) |months| {
        if (raw > @as(f64, @floatFromInt(months * 28 * DAY))) continue;
        step = months;
        break;
    }
    var result: Ticks = .{ .unit = if (step < 12) .month else .year };
    const date = civil_from_days(@intFromFloat(@floor(low / DAY)));
    var month = @divFloor(date.year * 12 + date.month - 1, step) * step;
    for (0..wanted + 1) |_| {
        const days = days_from_civil(@divFloor(month, 12), @mod(month, 12) + 1);
        const tick: f64 = @floatFromInt(days * DAY);
        if (tick > high or result.len == wanted) break;
        if (tick >= low) result.add(tick);
        month += step;
    }
    if (result.len == 0) result.add(low);
    return result;
}

const Date = struct { year: i64, month: i64, day: i64 };

// March starts the year in this arithmetic, so the leap day comes last. Each Gregorian
// 400-year era has 146097 days. Offset the calculation to the Unix epoch at the end.
fn days_from_civil(year: i64, month: i64) i64 {
    const shifted_year = year - @as(i64, @intFromBool(month <= 2));
    const era = @divFloor(shifted_year, 400);
    const year_of_era = @mod(shifted_year, 400);
    const march_month = @mod(month + 9, 12);
    const day_of_year = @divFloor(153 * march_month + 2, 5);
    return era * 146097 + year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year - 719468;
}

fn civil_from_days(days: i64) Date {
    const shifted = days + 719468;
    const era = @divFloor(shifted, 146097);
    const day_of_era = @mod(shifted, 146097);
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) +
        @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
    const year = year_of_era + era * 400;
    const day_of_year = day_of_era -
        (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
    const march_month = @divFloor(5 * day_of_year + 2, 153);
    const month = @mod(march_month + 2, 12) + 1;
    return .{
        .year = year + @as(i64, @intFromBool(month <= 2)),
        .month = month,
        .day = day_of_year - @divFloor(153 * march_month + 2, 5) + 1,
    };
}

fn time_label(tick: f64, unit: TimeUnit, buffer: []u8) Error![]const u8 {
    if (tick < TIME_LOW or tick > TIME_HIGH) return error.InvalidValue;
    const seconds: i64 = @intFromFloat(@floor(tick));
    const date = civil_from_days(@divFloor(seconds, DAY));
    const hour: u32 = @intCast(@divFloor(@mod(seconds, DAY), 3600));
    const minute: u32 = @intCast(@divFloor(@mod(seconds, 3600), 60));
    const second: u32 = @intCast(@mod(seconds, 60));
    const year: u32 = @intCast(date.year);
    const month: u32 = @intCast(date.month);
    const day: u32 = @intCast(date.day);
    return switch (unit) {
        .second => std.mem.print(buffer, "{d:0>2}:{d:0>2}:{d:0>2}", .{ hour, minute, second }),
        .minute, .hour => std.mem.print(buffer, "{d:0>2}:{d:0>2}", .{ hour, minute }),
        .day, .week => std.mem.print(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{
            year, month, day,
        }),
        .month => std.mem.print(buffer, "{d:0>4}-{d:0>2}", .{ year, month }),
        .year => std.mem.print(buffer, "{d:0>4}", .{year}),
    };
}

pub fn number_label(value: f64, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    const magnitude = @abs(value);
    if (magnitude != 0 and (magnitude < 0.001 or magnitude >= 1e7)) {
        return std.mem.print(buffer, "{e}", .{value});
    }
    return std.mem.print(buffer, "{d}", .{if (value == 0) @as(f64, 0) else value});
}

pub const LEGEND_MAX = 8;
pub const LEGEND_ROWS_MAX = 2;
pub const DrawError = Error || Canvas.Error || error{LegendTooLong};

pub const Axis = struct { scale: Scale, name: []const u8 = "", ticks: u8 = 6 };
pub const Legend = struct { name: []const u8, color: ColorToken };
pub const LayoutOptions = struct {
    x: ?Axis = null,
    y: ?Axis = null,
    title: []const u8 = "",
    legend: []const Legend = &.{},
};

const TickLabel = struct {
    part: f32,
    bytes: [LABEL_BYTES_MAX]u8 = undefined,
    len: u8 = 0,
    width: f32 = 0,

    fn text(label: *const TickLabel) []const u8 {
        return label.bytes[0..label.len];
    }
};

const TickLabels = struct {
    items: [TICKS_MAX]TickLabel = undefined,
    len: u8 = 0,
    width: f32 = 0,
};

const LegendSlot = struct { x: f32, row: u8, width: f32 };

/// Layout for a canvas content box in local coordinates. Draw the grid before marks and
/// the text after marks. Scales share the same area whether the renderer uses cells or pixels.
pub const Layout = struct {
    box: Canvas.Rect,
    area: Canvas.Rect,
    x_labels: TickLabels,
    y_labels: TickLabels,
    legend: [LEGEND_MAX]LegendSlot = undefined,
    legend_len: u8 = 0,
    legend_rows: u8 = 0,
    gap: f32,
    line: f32,
    swatch: f32,

    pub fn grid(layout: *const Layout, canvas: Canvas) Canvas.Error!void {
        const area = layout.area;
        if (area.width <= 0 or area.height <= 0) return;
        const dash = @max(layout.gap, layout.line / 5);
        const ink: Canvas.LineOptions = .{
            .color = .border,
            .width = stroke_width(canvas.ctx),
            .dash = .{ .on = dash, .off = dash },
        };
        for (layout.y_labels.items[0..layout.y_labels.len]) |label| {
            const y = area.y + (1 - label.part) * area.height;
            try canvas.line(.{ .x = area.x, .y = y }, .{ .x = area.x + area.width, .y = y }, ink);
        }
        for (layout.x_labels.items[0..layout.x_labels.len]) |label| {
            const x = area.x + label.part * area.width;
            try canvas.line(.{ .x = x, .y = area.y }, .{ .x = x, .y = area.y + area.height }, ink);
        }
    }

    /// Use the same options that went into `layout`.
    pub fn labels(layout: *const Layout, canvas: Canvas, options: LayoutOptions) Canvas.Error!void {
        const box = layout.box;
        const area = layout.area;
        const center = box.center().x;
        const ctx = canvas.ctx;
        const bottom = box.y + box.height;
        const ink: Canvas.TextOptions = .{ .role = .small, .color = .muted };
        const centered: Canvas.TextOptions = .{ .role = .small, .anchor = .middle };
        if (options.title.len != 0 and box.height >= layout.line) {
            const title = fit_text(ctx, .bold, options.title, box.width);
            try canvas.text(.{ .x = center, .y = box.y }, title, .{
                .role = .bold,
                .color = .strong,
                .anchor = .middle,
            });
        }
        if (area.width <= 0 or area.height <= 0) return;
        if (options.y) |axis| {
            const y = box.y + if (options.title.len != 0) layout.line else @as(f32, 0);
            const name = fit_text(ctx, .small, axis.name, box.width);
            if (name.len != 0) try canvas.text(.{ .x = box.x, .y = y }, name, ink);
        }
        try layout.axis_labels(canvas);
        const legend_top = bottom - @as(f32, @floatFromInt(layout.legend_rows)) * layout.line;
        if (options.x) |axis| {
            const name = fit_text(ctx, .small, axis.name, box.width);
            if (name.len != 0) {
                try canvas.text(.{ .x = center, .y = legend_top - layout.line }, name, centered);
            }
        }
        std.debug.assert(layout.legend_len <= options.legend.len);
        const entries = options.legend[0..layout.legend_len];
        for (layout.legend[0..layout.legend_len], entries) |slot, item| {
            const y = legend_top + @as(f32, @floatFromInt(slot.row)) * layout.line;
            const name = fit_text(ctx, .small, item.name, slot.width);
            if (name.len == 0) continue;
            const swatch: Canvas.TextOptions = .{ .role = .small, .color = item.color };
            try canvas.text(.{ .x = slot.x, .y = y }, "■", swatch);
            try canvas.text(.{ .x = slot.x + layout.swatch, .y = y }, name, ink);
        }
    }

    fn axis_labels(layout: *const Layout, canvas: Canvas) Canvas.Error!void {
        const box = layout.box;
        const area = layout.area;
        const bottom = area.y + area.height;
        var previous_y = bottom + layout.line;
        // Labels are sorted by screen position so greedy overlap tests work on reversed scales.
        var y_labels = layout.y_labels;
        std.mem.sort(TickLabel, y_labels.items[0..y_labels.len], {}, tick_less);
        for (y_labels.items[0..y_labels.len]) |label| {
            if (label.len == 0) continue;
            const centered = bottom - label.part * area.height - layout.line / 2;
            const y = std.math.clamp(centered, area.y, @max(area.y, bottom - layout.line));
            if (y + layout.line > previous_y) continue;
            previous_y = y;
            try canvas.text(.{ .x = area.x - layout.gap, .y = y }, label.text(), .{
                .role = .small,
                .color = .muted,
                .anchor = .end,
            });
        }
        var previous_x = box.x - layout.gap;
        var x_labels = layout.x_labels;
        std.mem.sort(TickLabel, x_labels.items[0..x_labels.len], {}, tick_less);
        for (x_labels.items[0..x_labels.len]) |label| {
            if (label.len == 0) continue;
            const centered = area.x + label.part * area.width - label.width / 2;
            const x = std.math.clamp(centered, box.x, @max(box.x, box.x + box.width - label.width));
            if (x < previous_x + layout.gap) continue;
            previous_x = x + label.width;
            try canvas.text(.{ .x = x, .y = bottom + layout.gap }, label.text(), .{
                .role = .small,
                .color = .muted,
            });
        }
    }
};

fn tick_less(_: void, a: TickLabel, b: TickLabel) bool {
    return a.part < b.part;
}

pub fn stroke_width(ctx: *const Context) f32 {
    return switch (ctx.metrics.unit) {
        .cell => 0.35,
        .pixel => @max(1, ctx.metrics.line / 20),
    };
}

/// Bound the work for user text and stop at a UTF-8 boundary. The returned text borrows `bytes`.
pub fn fit_text(ctx: *const Context, role: TextRole, bytes: []const u8, width: f32) []const u8 {
    var len = @min(bytes.len, LABEL_BYTES_MAX);
    for (0..LABEL_BYTES_MAX + 1) |_| {
        if (len == 0) return "";
        if (len == bytes.len or bytes[len] & 0xc0 != 0x80) {
            if (ctx.text_size(role, bytes[0..len]).width <= width) return bytes[0..len];
        }
        len -= 1;
    }
    unreachable;
}

pub fn axis_layout(ctx: *const Context, box: Canvas.Rect, options: LayoutOptions) DrawError!Layout {
    if (options.legend.len > LEGEND_MAX) return error.LegendTooLong;
    const gap = ctx.metrics.gap(.sm);
    const line = ctx.metrics.line;
    const x = try measure_axis(ctx, options.x, box.width / 2);
    const y = try measure_axis(ctx, options.y, @max(0, box.width / 3 - gap));
    const right = if (options.x != null or options.y != null) gap else 0;
    const left = if (y.len != 0) y.width + gap else right;
    const title_rows: f32 = @floatFromInt(@intFromBool(options.title.len != 0));
    const y_name_rows: f32 = if (options.y) |axis| name_rows(axis) else 0;
    const x_name_rows: f32 = if (options.x) |axis| name_rows(axis) else 0;
    const top = (title_rows + y_name_rows) * line;
    const foot = x_name_rows * line + if (x.len != 0) line + gap else @as(f32, 0);
    var result: Layout = .{
        .box = box,
        .area = .{
            .x = box.x + left,
            .y = box.y + top,
            .width = @max(0, box.width - left - right),
            .height = 0,
        },
        .x_labels = x,
        .y_labels = y,
        .gap = gap,
        .line = line,
        .swatch = ctx.text_size(.small, "■").width + gap,
    };
    const room = @max(0, box.height - top - foot - 2 * line);
    const rows: u8 = @intFromFloat(@min(LEGEND_ROWS_MAX, @floor(room / line)));
    place_legend(&result, ctx, options.legend, rows);
    result.area.height = @max(0, box.height - top - foot - line *
        @as(f32, @floatFromInt(result.legend_rows)));
    return result;
}

fn name_rows(axis: Axis) f32 {
    return @floatFromInt(@intFromBool(axis.name.len != 0));
}

fn place_legend(result: *Layout, ctx: *const Context, entries: []const Legend, max_rows: u8) void {
    std.debug.assert(entries.len <= LEGEND_MAX);
    if (max_rows == 0 or result.swatch >= result.box.width) return;
    var left: f32 = 0;
    var row: u8 = 0;
    for (entries) |entry| {
        const name = fit_text(ctx, .small, entry.name, result.box.width - result.swatch);
        if (name.len == 0) break;
        const width = ctx.text_size(.small, name).width;
        const take = result.swatch + width;
        if (left + take > result.box.width) {
            left = 0;
            row += 1;
            if (row >= max_rows) break;
        }
        result.legend[result.legend_len] = .{
            .x = result.box.x + left,
            .row = row,
            .width = width,
        };
        result.legend_len += 1;
        result.legend_rows = row + 1;
        left += take + 2 * result.gap;
    }
}

fn measure_axis(ctx: *const Context, axis: ?Axis, max_width: f32) Error!TickLabels {
    var result: TickLabels = .{};
    const active = axis orelse return result;
    const ticks = try active.scale.ticks(active.ticks);
    for (ticks.slice()) |tick| {
        var label: TickLabel = .{ .part = @floatCast(try active.scale.unit_part(tick)) };
        const names = switch (active.scale) {
            .category, .point => |names| names,
            else => null,
        };
        const bytes = if (names) |text|
            text[@intFromFloat(tick)]
        else
            try active.scale.label(tick, ticks.unit, &label.bytes);
        const fit = fit_text(ctx, .small, bytes, max_width);
        if (names != null) @memcpy(label.bytes[0..fit.len], fit);
        label.len = @intCast(fit.len);
        label.width = ctx.text_size(.small, fit).width;
        result.width = @max(result.width, label.width);
        result.items[result.len] = label;
        result.len += 1;
    }
    return result;
}

pub fn empty(canvas: Canvas, box: Canvas.Rect) Canvas.Error!void {
    const bytes = fit_text(canvas.ctx, .small, "No data", box.width);
    return canvas.text(box.center(), bytes, .{
        .role = .small,
        .color = .muted,
        .anchor = .middle,
        .baseline = .middle,
    });
}
