//! Compile a single-line civil date and time pattern before passing it to a picker.
const std = @import("std");
const Date = @import("calendar.zig").Date;
const Time = @import("time_field.zig").Time;
const DatePattern = @This();

pub const SOURCE_BYTES_MAX = 96;
pub const OUTPUT_BYTES_MAX = 128;
pub const ParseError = error{ InvalidPattern, PatternTooLong, DisplayTooLong };

// A token is one literal byte or one directive. No token borrows the input.
const Token = enum(u16) { _ };
const FIELD_BASE = 256;
comptime {
    std.debug.assert(@sizeOf(Token) == 2);
}

tokens: [SOURCE_BYTES_MAX]Token = undefined,
count: u8,

const Field = enum(u8) {
    year = 'Y',
    year_short = 'y',
    century = 'C',
    month = 'm',
    month_name = 'B',
    month_short = 'b',
    month_short_alias = 'h',
    day = 'd',
    day_space = 'e',
    weekday_name = 'A',
    weekday_short = 'a',
    weekday_sunday = 'w',
    weekday_monday = 'u',
    day_of_year = 'j',
    hours = 'H',
    hour_space = 'k',
    hour_12 = 'I',
    hour_12_space = 'l',
    minutes = 'M',
    seconds = 'S',
    period = 'p',
    period_lower = 'P',
    date_iso = 'F',
    date_short = 'D',
    date_locale = 'x',
    time_short = 'R',
    time_full = 'T',
    time_locale = 'X',
    time_12 = 'r',

    fn maximum(field: Field) u8 {
        return switch (field) {
            .year => 4,
            .weekday_sunday, .weekday_monday => 1,
            .day_of_year, .month_short, .month_short_alias, .weekday_short => 3,
            .month_name, .weekday_name => 9,
            .date_iso => 10,
            .date_short, .date_locale, .time_full, .time_locale => 8,
            .time_short => 5,
            .time_12 => 11,
            .year_short, .century, .month, .day, .day_space, .hours, .hour_space => 2,
            .hour_12, .hour_12_space, .minutes, .seconds, .period, .period_lower => 2,
        };
    }
};

/// Accept ordinary UTF-8 text, `%%`, and the civil directives in `Field`.
/// Names are English. Zone, epoch, locale modifiers, and control characters are not accepted.
pub fn parse(source: []const u8) ParseError!DatePattern {
    if (source.len > SOURCE_BYTES_MAX) return error.PatternTooLong;
    if (source.len == 0 or !std.unicode.utf8ValidateSlice(source)) return error.InvalidPattern;
    var pattern: DatePattern = .{ .count = 0 };
    var maximum: u16 = 0;
    var index: usize = 0;
    for (0..SOURCE_BYTES_MAX) |_| {
        if (index == source.len) break;
        const byte = source[index];
        index += 1;
        if (byte < ' ' or byte == 127) return error.InvalidPattern;
        const token, const width = if (byte == '%') directive: {
            if (index == source.len) return error.InvalidPattern;
            const kind = source[index];
            index += 1;
            if (kind == '%') break :directive .{ @as(u16, '%'), @as(u8, 1) };
            const field = std.enums.fromInt(Field, kind) orelse return error.InvalidPattern;
            break :directive .{ FIELD_BASE + @as(u16, kind), field.maximum() };
        } else .{ @as(u16, byte), @as(u8, 1) };
        maximum += width;
        if (maximum > OUTPUT_BYTES_MAX) return error.DisplayTooLong;
        pattern.tokens[pattern.count] = @fromBackingInt(token);
        pattern.count += 1;
    }
    return pattern;
}

/// Render valid civil fields. Date-only callers can pass midnight for `time`.
pub fn write(
    pattern: *const DatePattern,
    writer: *std.Io.Writer,
    date: Date,
    time: Time,
) std.Io.Writer.Error!void {
    std.debug.assert(date.valid());
    std.debug.assert(time.valid());
    for (pattern.tokens[0..pattern.count]) |token| {
        const value = @backingInt(token);
        if (value < FIELD_BASE) {
            try writer.writeByte(@intCast(value));
        } else {
            const field: Field = @fromBackingInt(@as(u8, @intCast(value - FIELD_BASE)));
            try write_field(writer, field, date, time);
        }
    }
}

const MONTHS = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};
const WEEKDAYS = [_][]const u8{
    "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
};

fn write_field(
    writer: *std.Io.Writer,
    field: Field,
    date: Date,
    time: Time,
) std.Io.Writer.Error!void {
    const hour_12 = (time.hour + 11) % 12 + 1;
    const period = if (time.hour < 12) "AM" else "PM";
    switch (field) {
        .year => try writer.print("{d:0>4}", .{date.year}),
        .year_short => try writer.print("{d:0>2}", .{date.year % 100}),
        .century => try writer.print("{d:0>2}", .{@divTrunc(date.year, 100)}),
        .month => try writer.print("{d:0>2}", .{date.month}),
        .month_name => try writer.writeAll(MONTHS[date.month - 1]),
        .month_short, .month_short_alias => try writer.writeAll(MONTHS[date.month - 1][0..3]),
        .day => try writer.print("{d:0>2}", .{date.day}),
        .day_space => try writer.print("{d: >2}", .{date.day}),
        .weekday_name => try writer.writeAll(WEEKDAYS[date.weekday()]),
        .weekday_short => try writer.writeAll(WEEKDAYS[date.weekday()][0..3]),
        .weekday_sunday => try writer.print("{d}", .{(date.weekday() + 1) % 7}),
        .weekday_monday => try writer.print("{d}", .{date.weekday() + 1}),
        .day_of_year => try writer.print("{d:0>3}", .{day_of_year(date)}),
        .hours => try writer.print("{d:0>2}", .{time.hour}),
        .hour_space => try writer.print("{d: >2}", .{time.hour}),
        .hour_12 => try writer.print("{d:0>2}", .{hour_12}),
        .hour_12_space => try writer.print("{d: >2}", .{hour_12}),
        .minutes => try writer.print("{d:0>2}", .{time.minute}),
        .seconds => try writer.print("{d:0>2}", .{time.second}),
        .period => try writer.writeAll(period),
        .period_lower => try writer.writeAll(if (time.hour < 12) "am" else "pm"),
        .date_iso => try writer.writeAll(&date.iso_text()),
        .date_short, .date_locale => try writer.print("{d:0>2}/{d:0>2}/{d:0>2}", .{
            date.month, date.day, date.year % 100,
        }),
        .time_short => try writer.print("{d:0>2}:{d:0>2}", .{ time.hour, time.minute }),
        .time_full, .time_locale => try writer.print("{d:0>2}:{d:0>2}:{d:0>2}", .{
            time.hour, time.minute, time.second,
        }),
        .time_12 => try writer.print("{d:0>2}:{d:0>2}:{d:0>2} {s}", .{
            hour_12, time.minute, time.second, period,
        }),
    }
}

fn day_of_year(date: Date) u16 {
    const offsets = [_]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    const leap = date.year % 4 == 0 and (date.year % 100 != 0 or date.year % 400 == 0);
    return offsets[date.month - 1] + date.day + @intFromBool(date.month > 2 and leap);
}
