const builtin = @import("builtin");
const std = @import("std");

/// The seconds since 1970 of an RFC 3339 time in UTC (`2026-11-22T10:00:00.000Z`); null for
/// another form.
pub fn epoch_seconds(text: []const u8) ?i64 {
    if (text.len < 20 or text[text.len - 1] != 'Z') return null;
    if (text[4] != '-' or text[7] != '-' or text[10] != 'T') return null;
    if (text[13] != ':' or text[16] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    return days_from_civil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
}

fn digits(text: []const u8) ?i64 {
    var value: i64 = 0;
    for (text) |char| {
        if (char < '0' or char > '9') return null;
        value = value * 10 + (char - '0');
    }
    return value;
}

/// The days from 1970-01-01 to a date of the Gregorian calendar: the `days_from_civil`
/// algorithm of Howard Hinnant's "chrono-Compatible Low-Level Date Algorithms".
fn days_from_civil(year: i64, month: i64, day: i64) i64 {
    const year_from_march = if (month <= 2) year - 1 else year;
    const era = @divFloor(year_from_march, 400);
    const year_of_era = year_from_march - era * 400;
    const month_from_march = @mod(month + 9, 12);
    const day_of_year = @divFloor(153 * month_from_march + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

/// The milliseconds since 1970 of an RFC 3339 UTC time (`2026-11-22T10:00:00.123Z`).
pub fn epoch_ms(text: []const u8) ?i64 {
    const secs = epoch_seconds(text) orelse return null;
    var frac_ms: i64 = 0;
    if (text.len > 20 and text[19] == '.') {
        const frac = text[20 .. text.len - 1];
        var place: i64 = 100;
        for (frac) |char| {
            if (char < '0' or char > '9') return null;
            if (place > 0) {
                frac_ms += @as(i64, char - '0') * place;
                place = @divTrunc(place, 10);
            }
        }
    }
    return secs * 1000 + frac_ms;
}

/// Local timezone offset in seconds east of UTC at `epoch_s`. Returns 0 when unavailable.
pub fn local_offset_s(epoch_s: i64) i64 {
    if (builtin.os.tag == .macos or builtin.os.tag == .linux or
        builtin.os.tag == .freebsd or builtin.os.tag == .openbsd or
        builtin.os.tag == .netbsd)
    {
        const tm = extern struct {
            tm_sec: c_int,
            tm_min: c_int,
            tm_hour: c_int,
            tm_mday: c_int,
            tm_mon: c_int,
            tm_year: c_int,
            tm_wday: c_int,
            tm_yday: c_int,
            tm_isdst: c_int,
            tm_gmtoff: c_long,
            tm_zone: ?[*:0]const u8,
        };
        const C = struct {
            extern "c" fn localtime_r(timep: *const i64, result: *tm) ?*tm;
        };
        var out: tm = std.mem.zeroes(tm);
        if (C.localtime_r(&epoch_s, &out) != null) {
            return @intCast(out.tm_gmtoff);
        }
    }
    return 0;
}
