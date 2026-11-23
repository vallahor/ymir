//! Scales and tick labels for plots in cells or logical pixels.
const std = @import("std");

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

/// Time values are UTC Unix seconds. Category values are zero-based indices; their
/// centers cover the range, with half a band on either end. Inverse values are fractional.
pub const Scale = union(enum) {
    linear: Span,
    log: Span,
    time: Span,
    category: []const []const u8,

    pub fn domain(scale: Scale) Error!Span {
        const span: Span = switch (scale) {
            .linear, .log, .time => |span| span,
            .category => |labels| .{ .start = -0.5, .end = number(labels.len) - 0.5 },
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
        const part = if (scale == .log) fraction(log_span(span), @log10(value)) else fraction(span, value);
        return interpolate(range, part);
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
            .category => |labels| category_ticks(labels.len, wanted),
        };
    }

    pub fn label(scale: Scale, tick: f64, unit: TimeUnit, buffer: []u8) Error![]const u8 {
        if (!std.math.isFinite(tick)) return error.InvalidValue;
        return switch (scale) {
            .category => |labels| blk: {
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
    step *= if (raw <= step) @as(f128, 1) else if (raw <= 2 * step) 2 else if (raw <= 5 * step) 5 else 10;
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
    const sizes = [_]i64{ 1, 2, 3, 6, 12, 24, 60, 120, 240, 600, 1200, 2400, 6000, 12000, 24000, 60000, 120000 };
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
