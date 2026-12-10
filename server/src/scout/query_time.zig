//! Relative and calendar times in a `query{}` `where`: "-7d", "-90m", "-30s" or "2026-12-01"
//! on a time column become the number that the column stores. The unit is a property of the
//! column, never guessed from the value.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const query_next = @import("query_next.zig");

/// The unit that a time column stores.
pub const TimeUnit = enum { ms, s };

pub const TimeColumn = struct { name: []const u8, unit: TimeUnit };

/// The tables with time columns. A name that is not here has no time column.
const TimeTable = enum { runs, mail, files, commits, blame, symbol_history };

/// The time columns of `table`; empty for a table with none.
pub fn columns_of(table: []const u8) []const TimeColumn {
    const known = std.meta.stringToEnum(TimeTable, table) orelse return &.{};
    return switch (known) {
        .runs => &.{
            .{ .name = "created", .unit = .ms },
            .{ .name = "ended", .unit = .ms },
        },
        .mail => &.{.{ .name = "at", .unit = .ms }},
        .files => &.{
            .{ .name = "mtime", .unit = .s },
            .{ .name = "modified", .unit = .s },
        },
        .commits, .blame, .symbol_history => &.{.{ .name = "date", .unit = .s }},
    };
}

/// The value that the Next step puts in place of a bad time.
pub const EXAMPLE: []const u8 = "-1d";

/// Nested `where` tables deeper than this keep their values.
const DEPTH_MAX: u32 = 8;
/// The largest relative amount: 1000 years in seconds fits every unit in i64 ms.
const AMOUNT_S_MAX: i64 = 1000 * 366 * 86_400;

const Span = enum(u8) {
    s = 's',
    m = 'm',
    h = 'h',
    d = 'd',
    w = 'w',

    fn seconds(span: Span) i64 {
        return switch (span) {
            .s => 1,
            .m => 60,
            .h => 3_600,
            .d => 86_400,
            .w => 7 * 86_400,
        };
    }
};

/// The time `text` names, in ms since the epoch: "-<n><s|m|h|d|w>" before `now_ms`, or a
/// "YYYY-MM-DD" day at 00:00 UTC. Null when `text` is neither.
pub fn parse_ms(text: []const u8, now_ms: i64) ?i64 {
    if (text.len >= 3 and text[0] == '-') {
        const span = std.enums.fromInt(Span, text[text.len - 1]) orelse return null;
        const amount = std.fmt.parseInt(i64, text[1 .. text.len - 1], 10) catch return null;
        if (amount < 0) return null;
        const seconds = std.math.mul(i64, amount, span.seconds()) catch return null;
        if (seconds > AMOUNT_S_MAX) return null;
        return now_ms - seconds * 1000;
    }
    return parse_date_ms(text);
}

fn parse_date_ms(text: []const u8) ?i64 {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
    for (text, 0..) |c, index| {
        if (index == 4 or index == 7) continue;
        if (!std.ascii.isDigit(c)) return null;
    }
    const year = std.fmt.parseInt(i64, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, text[8..10], 10) catch return null;
    if (month < 1 or month > 12 or day < 1) return null;
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const lengths = [12]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > lengths[month - 1]) return null;
    return days_from_civil(year, month, day) * 86_400_000;
}

/// Days since 1970-01-01 of a proleptic Gregorian date (the era form of the civil calendar).
fn days_from_civil(year_in: i64, month: u8, day: u8) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const m: i64 = month;
    const month_index = if (m > 2) m - 3 else m + 9;
    const day_of_year = @divFloor(153 * month_index + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
}

fn in_unit(ms: i64, unit: TimeUnit) i64 {
    return switch (unit) {
        .ms => ms,
        .s => @divFloor(ms, 1000),
    };
}

/// The operators whose value is text, not a time.
const TextOp = enum {
    like,
    contains,
    icontains,
    prefix,
    starts_with,
    suffix,
    ends_with,
    null,
};

/// The operators that hold more conditions.
const NestOp = enum { any, not };

pub const Resolved = union(enum) {
    ok: ObjectMap,
    /// The text that names no time.
    bad: []const u8,
};

/// `obj` with each time string of a time column in `where` replaced by its number in the
/// column's unit. `columns` lists the time columns of the table.
pub fn resolve_where(
    arena: Allocator,
    obj: ObjectMap,
    columns: []const TimeColumn,
    now_ms: i64,
) Allocator.Error!Resolved {
    if (columns.len == 0) return .{ .ok = obj };
    const where = obj.get("where") orelse return .{ .ok = obj };
    if (where != .object) return .{ .ok = obj };
    var bad: ?[]const u8 = null;
    const fixed = try resolve_table(arena, where.object, columns, now_ms, 0, &bad);
    if (bad) |text| return .{ .bad = text };
    return .{ .ok = try query_next.with_arg(arena, obj, "where", .{ .object = fixed }) };
}

fn resolve_table(
    arena: Allocator,
    where: ObjectMap,
    columns: []const TimeColumn,
    now_ms: i64,
    depth: u32,
    bad: *?[]const u8,
) Allocator.Error!ObjectMap {
    if (depth >= DEPTH_MAX) return where;
    var out: ObjectMap = .empty;
    var it = where.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        const fixed: Value = if (std.meta.stringToEnum(NestOp, key)) |nest| switch (nest) {
            .any => if (value == .array) blk: {
                var items: std.json.Array = try .initCapacity(arena, value.array.items.len);
                for (value.array.items) |branch| {
                    items.appendAssumeCapacity(if (branch == .object) .{
                        .object = try resolve_table(
                            arena,
                            branch.object,
                            columns,
                            now_ms,
                            depth + 1,
                            bad,
                        ),
                    } else branch);
                }
                break :blk .{ .array = items };
            } else value,
            .not => if (value == .object) .{
                .object = try resolve_table(arena, value.object, columns, now_ms, depth + 1, bad),
            } else value,
        } else if (unit_of(columns, key)) |unit|
            try resolve_condition(arena, value, unit, now_ms, depth + 1, bad)
        else
            value;
        try out.put(arena, key, fixed);
    }
    return out;
}

fn unit_of(columns: []const TimeColumn, name: []const u8) ?TimeUnit {
    for (columns) |column| if (std.mem.eql(u8, column.name, name)) return column.unit;
    return null;
}

fn resolve_condition(
    arena: Allocator,
    value: Value,
    unit: TimeUnit,
    now_ms: i64,
    depth: u32,
    bad: *?[]const u8,
) Allocator.Error!Value {
    if (depth >= DEPTH_MAX) return value;
    switch (value) {
        .string => |text| return resolve_text(text, unit, now_ms, bad),
        .array => |arr| {
            var items: std.json.Array = try .initCapacity(arena, arr.items.len);
            for (arr.items) |item| {
                items.appendAssumeCapacity(if (item == .string)
                    resolve_text(item.string, unit, now_ms, bad)
                else
                    item);
            }
            return .{ .array = items };
        },
        .object => |ops| {
            var out: ObjectMap = .empty;
            var it = ops.iterator();
            while (it.next()) |entry| {
                const op = entry.key_ptr.*;
                const arg = entry.value_ptr.*;
                const fixed = if (std.meta.stringToEnum(TextOp, op) != null)
                    arg
                else
                    try resolve_condition(arena, arg, unit, now_ms, depth + 1, bad);
                try out.put(arena, op, fixed);
            }
            return .{ .object = out };
        },
        else => return value,
    }
}

fn resolve_text(text: []const u8, unit: TimeUnit, now_ms: i64, bad: *?[]const u8) Value {
    if (std.fmt.parseInt(i64, text, 10)) |number| return .{ .integer = number } else |_| {}
    if (parse_ms(text, now_ms)) |ms| return .{ .integer = in_unit(ms, unit) };
    if (bad.* == null) bad.* = text;
    return .{ .string = text };
}

/// The error for a `where` time that names no time: the valid forms, and the model's own
/// query with that text replaced by `EXAMPLE`.
pub fn bad_time_error(
    arena: Allocator,
    obj: ObjectMap,
    text: []const u8,
) Allocator.Error![]const u8 {
    const fixed = if (obj.get("where")) |where|
        try query_next.with_arg(arena, obj, "where", try replace_text(arena, where, text, 0))
    else
        obj;
    return std.fmt.allocPrint(
        arena,
        "Error: query: \"{s}\" is not a time; use \"-1d\", \"-90m\", \"-30s\" or " ++
            "\"2026-12-01\".\nNext step: {s}",
        .{ text, try query_next.render_call(arena, fixed) },
    );
}

fn replace_text(
    arena: Allocator,
    value: Value,
    text: []const u8,
    depth: u32,
) Allocator.Error!Value {
    if (depth >= DEPTH_MAX) return value;
    switch (value) {
        .string => |s| return if (std.mem.eql(u8, s, text)) .{ .string = EXAMPLE } else value,
        .array => |arr| {
            var items: std.json.Array = try .initCapacity(arena, arr.items.len);
            for (arr.items) |item| {
                items.appendAssumeCapacity(try replace_text(arena, item, text, depth + 1));
            }
            return .{ .array = items };
        },
        .object => |map| {
            var out: ObjectMap = .empty;
            var it = map.iterator();
            while (it.next()) |entry| {
                try out.put(
                    arena,
                    entry.key_ptr.*,
                    try replace_text(arena, entry.value_ptr.*, text, depth + 1),
                );
            }
            return .{ .object = out };
        },
        else => return value,
    }
}

/// The model's query with its time strings resolved for `table`, or the error text.
pub fn resolve_query(
    arena: Allocator,
    table: []const u8,
    obj: ObjectMap,
    own: ObjectMap,
    now_ms: i64,
) Allocator.Error!union(enum) { ok: ObjectMap, err: []const u8 } {
    return switch (try resolve_where(arena, obj, columns_of(table), now_ms)) {
        .ok => |fixed| .{ .ok = fixed },
        .bad => |text| .{ .err = try bad_time_error(arena, own, text) },
    };
}

test "query_time: relative spans and dates" {
    const now: i64 = 1_000_000_000_000;
    try std.testing.expectEqual(now - 7 * 86_400_000, parse_ms("-7d", now).?);
    try std.testing.expectEqual(now - 90 * 60_000, parse_ms("-90m", now).?);
    try std.testing.expectEqual(now - 30_000, parse_ms("-30s", now).?);
    try std.testing.expectEqual(@as(i64, 0), parse_ms("1970-01-01", now).?);
    try std.testing.expectEqual(@as(i64, 1_764_547_200_000), parse_ms("2025-12-01", now).?);
    try std.testing.expectEqual(@as(?i64, null), parse_ms("-1 day", now));
    try std.testing.expectEqual(@as(?i64, null), parse_ms("2026-02-30", now));
    try std.testing.expectEqual(@as(?i64, null), parse_ms("7d", now));
}
