//! os.time, os.date and os.clock as Lua's loslib.c gives them (libc).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// SIZETIMEFMT: the bytes of one strftime conversion.
const DATE_PART_MAX = 250;
const STRFTIME_ONE = "aAbBcCdDeFgGhHIjmMnprRStTuUVwWxXyYzZ%";
const STRFTIME_E = "cCxXyY"; // %E with these
const STRFTIME_O = "deHImMSuUVwWy"; // %O with these
const TM_YEAR_BASE = 1900;
pub const TIME_LINE = "time result cannot be represented in this installation";
pub const DATE_LINE = "date result cannot be represented in this installation";

/// struct tm of macOS and glibc (both have tm_gmtoff and tm_zone after tm_isdst).
pub const Tm = extern struct {
    tm_sec: c_int = 0,
    tm_min: c_int = 0,
    tm_hour: c_int = 0,
    tm_mday: c_int = 0,
    tm_mon: c_int = 0,
    tm_year: c_int = 0,
    tm_wday: c_int = 0,
    tm_yday: c_int = 0,
    tm_isdst: c_int = 0,
    tm_gmtoff: c_long = 0,
    tm_zone: ?[*:0]const u8 = null,
};

extern "c" fn time(t: ?*i64) i64;
extern "c" fn clock() c_long;
extern "c" fn mktime(tm: *Tm) i64;
extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
extern "c" fn gmtime_r(t: *const i64, out: *Tm) ?*Tm;
// The Windows C runtime has the same calls as _localtime64_s and _gmtime64_s: arguments swapped,
// 0 on success. Its struct tm ends at tm_isdst; the larger Tm only leaves the last fields unset.
extern "c" fn _localtime64_s(out: *Tm, t: *const i64) c_int;
extern "c" fn _gmtime64_s(out: *Tm, t: *const i64) c_int;
const IS_WINDOWS = @import("builtin").os.tag == .windows;

/// gmtime (utc) or localtime of t into out; false when t has no such time.
fn broken_down(utc: bool, t: *const i64, out: *Tm) bool {
    if (IS_WINDOWS) return (if (utc) _gmtime64_s(out, t) else _localtime64_s(out, t)) == 0;
    return (if (utc) gmtime_r(t, out) else localtime_r(t, out)) != null;
}
extern "c" fn strftime(s: [*]u8, max: usize, format: [*:0]const u8, tm: *const Tm) usize;

/// CLOCKS_PER_SEC: one million on macOS and glibc (XSI), one thousand on Windows.
const CLOCKS_PER_SEC = if (IS_WINDOWS) 1_000 else 1_000_000;

pub fn now() i64 {
    return time(null);
}

pub fn cpu_seconds() f64 {
    return @as(f64, @floatFromInt(clock())) / CLOCKS_PER_SEC;
}

/// One field os.time reads (getfield): its default (< 0: required) and the base its tm field
/// counts from.
pub const TimeField = struct { name: []const u8, def: i64, delta: i64 };

pub const TIME_FIELDS = [6]TimeField{
    .{ .name = "year", .def = -1, .delta = TM_YEAR_BASE },
    .{ .name = "month", .def = -1, .delta = 1 },
    .{ .name = "day", .def = -1, .delta = 0 },
    .{ .name = "hour", .def = 12, .delta = 0 }, // a table without hour: noon
    .{ .name = "min", .def = 0, .delta = 0 },
    .{ .name = "sec", .def = 0, .delta = 0 },
};

pub const FieldValue = union(enum) { absent, int: i64, other };

pub const Field = union(enum) { ok: c_int, err: []const u8 };

/// getfield (loslib.c): the tm value of field f; err: the error to raise.
pub fn time_field(arena: Allocator, f: TimeField, v: FieldValue) Allocator.Error!Field {
    var n: i64 = undefined;
    switch (v) {
        .other => return .{ .err = try arena.print("field '{s}' is not an integer", .{f.name}) },
        .absent => {
            if (f.def < 0) return .{
                .err = try arena.print("field '{s}' missing in date table", .{f.name}),
            };
            n = f.def;
        },
        .int => |x| {
            const inside =
                if (x >= 0) x - f.delta <= std.math.maxInt(i32) else std.math.minInt(i32) +
                f.delta <= x;
            if (!inside) return .{
                .err = try arena.print("field '{s}' is out-of-bound", .{f.name}),
            };
            n = x - f.delta;
        },
    }
    return .{ .ok = @intCast(n) };
}

pub const Made = union(enum) { time: struct { t: i64, tm: Tm }, err: []const u8 };

/// mktime of the fields (TIME_FIELDS order); isdst < 0: unknown. tm: normalized.
pub fn make_time(fields: [6]c_int, isdst: c_int) Made {
    var tm: Tm = .{
        .tm_year = fields[0],
        .tm_mon = fields[1],
        .tm_mday = fields[2],
        .tm_hour = fields[3],
        .tm_min = fields[4],
        .tm_sec = fields[5],
        .tm_isdst = isdst,
    };
    const r = mktime(&tm);
    if (r == -1) return .{ .err = TIME_LINE };
    return .{ .time = .{ .t = r, .tm = tm } };
}

pub const TmField = struct { name: []const u8, value: i64 };

/// setallfields (loslib.c): tm's fields as os.date("*t") gives them; isdst when known.
pub fn tm_fields(tm: *const Tm) [8]TmField {
    return .{
        .{ .name = "year", .value = @as(i64, tm.tm_year) + TM_YEAR_BASE },
        .{ .name = "month", .value = @as(i64, tm.tm_mon) + 1 },
        .{ .name = "day", .value = tm.tm_mday },
        .{ .name = "hour", .value = tm.tm_hour },
        .{ .name = "min", .value = tm.tm_min },
        .{ .name = "sec", .value = tm.tm_sec },
        .{ .name = "yday", .value = @as(i64, tm.tm_yday) + 1 },
        .{ .name = "wday", .value = @as(i64, tm.tm_wday) + 1 },
    };
}

/// checkoption: the length of one conversion spec at the start of s, 0 = invalid.
fn date_spec(s: []const u8) usize {
    if (s.len >= 1 and std.mem.findScalar(u8, STRFTIME_ONE, s[0]) != null) return 1;
    if (s.len >= 2 and s[0] == 'E' and std.mem.findScalar(u8, STRFTIME_E, s[1]) != null) return 2;
    if (s.len >= 2 and s[0] == 'O' and std.mem.findScalar(u8, STRFTIME_O, s[1]) != null) return 2;
    return 0;
}

pub const Date = union(enum) { text: []const u8, table: Tm, err: []const u8, bad_arg: []const u8 };

/// os.date(format, t): the text, or with "*t" the fields; err: the error to raise; bad_arg: as
/// a bad argument #1.
pub fn date(arena: Allocator, format: []const u8, t: i64) Allocator.Error!Date {
    var f = format;
    const utc = f.len > 0 and f[0] == '!';
    if (utc) f = f[1..];
    var tm: Tm = .{};
    if (!broken_down(utc, &t, &tm)) return .{ .err = DATE_LINE };
    if (std.mem.startsWith(u8, f, "*t")) return .{ .table = tm };
    var out: std.ArrayList(u8) = .empty;
    var buf: [DATE_PART_MAX]u8 = undefined;
    var spec: [4]u8 = undefined;
    var i: usize = 0;
    while (i < f.len) {
        if (f[i] != '%') {
            try out.append(arena, f[i]);
            i += 1;
            continue;
        }
        const n = date_spec(f[i + 1 ..]);
        if (n == 0) return .{
            .bad_arg = try arena.print("invalid conversion specifier '{s}'", .{f[i..]}),
        };
        assert(n + 2 <= spec.len);
        @memcpy(spec[0 .. n + 1], f[i..][0 .. n + 1]);
        spec[n + 1] = 0;
        const k = strftime(&buf, buf.len, spec[0 .. n + 1 :0], &tm);
        try out.appendSlice(arena, buf[0..k]);
        i += 1 + n;
    }
    return .{ .text = out.items };
}

test "os.date formats UTC dates as loslib.c" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "1970-01-01 00:00:00",
        (try date(arena, "!%Y-%m-%d %H:%M:%S", 0)).text,
    );
    try std.testing.expectEqualStrings(
        "Tuesday November 318 PM",
        (try date(arena, "!%A %B %j %p", 1700000000)).text,
    );
    try std.testing.expectEqualStrings(
        "invalid conversion specifier '%Ez'",
        (try date(arena, "%Ez", 0)).bad_arg,
    );
    try std.testing.expectEqual(
        @as(i64, 2023),
        tm_fields(&(try date(arena, "!*t", 1700000000)).table)[0].value,
    );
}
