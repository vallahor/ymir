//! The ymir product version: `YEAR.wWEEK.dDAY.LN-CHANNEL`, for example `2026.w49.d3.a1-nightly`
//! (2026-12-02, a Wednesday). User decision (lesson 150):
//! docs/lessons/decisions/version-scheme-is-calendar-based-with-a-channel.md.
//!
//! The fields name the release date in UTC, without leading zeros: YEAR, the week of the year
//! (`w1` holds January 1, a new week starts on each WEEK_START day; not the ISO week, which can
//! put January 1 in a week of the year before and break the order) and the week day (`d1` is
//! WEEK_START). LN is the build of that day and channel (a1 ... a9, b1 ... z9), and CHANNEL is
//! `stable` or `nightly`. An optional `+META` suffix (letters, digits and dots; a release from
//! a tree with changes adds `+dirty`) is checked and has no order. build.zig, the release tools
//! (tools/release), the server and the clients use this one parser; `next_release` gives the
//! version of a new release.

const std = @import("std");
const Writer = std.Io.Writer;

const Version = @This();

year: u16,
/// The day of the year that `w` and `d` name: 1 is January 1.
day_of_year: u16,
/// The build of the day: 0 is a1, 8 is a9, 9 is b1, COUNTER_MAX is z9.
counter: u8,
channel: Channel,

pub const Channel = enum { stable, nightly };
pub const WeekDay = enum(u3) { monday, tuesday, wednesday, thursday, friday, saturday, sunday };

/// The week day that is d1 and that starts a new week: Monday. User decision (lesson 150): a
/// change is this one line.
pub const WEEK_START: WeekDay = .monday;
/// The last week of a year (`week`): a leap year whose January 1 is the last week day (2040)
/// reaches week 54.
pub const WEEKS_MAX: u8 = 54;
/// The letters a to z and the digits 1 to 9 of the build counter.
pub const COUNTER_LETTERS: u8 = 26;
pub const COUNTER_DIGITS: u8 = 9;
/// z9: a build of the day after it is an error.
pub const COUNTER_MAX: u8 = COUNTER_LETTERS * COUNTER_DIGITS - 1;
pub const YEAR_MAX: u16 = 9999;
/// The longest version text, with its META.
pub const BYTES_MAX: u32 = 64;
/// The version of a build without `-Dversion`: a local build, which has no release version.
pub const DEV = "dev";

pub const Error = error{ BadFormat, BadDate, BadCounter, BadChannel };
/// The most lines of the tag list that `next_release` reads.
pub const TAGS_MAX: u32 = 1 << 16;

comptime {
    std.debug.assert(COUNTER_MAX == 233);
}

/// The version of a release made on `year`-`month`-`day`.
pub fn init(year: u16, month: u8, day: u8, counter: u8, channel: Channel) Error!Version {
    if (year == 0 or year > YEAR_MAX) return error.BadDate;
    if (month == 0 or month > 12) return error.BadDate;
    if (day == 0 or day > days_in_month(year, month)) return error.BadDate;
    if (counter > COUNTER_MAX) return error.BadCounter;
    var day_of_year: u16 = day;
    for (1..month) |before| day_of_year += days_in_month(year, @intCast(before));
    return .{ .year = year, .day_of_year = day_of_year, .counter = counter, .channel = channel };
}

/// The version of week `week_number`, week day `week_day_number` of `year`; BadDate when that
/// pair names no day of the year.
pub fn from_week(
    year: u16,
    week_number: u8,
    week_day_number: u8,
    counter: u8,
    channel: Channel,
) Error!Version {
    if (year == 0 or year > YEAR_MAX) return error.BadDate;
    if (week_number == 0 or week_number > WEEKS_MAX) return error.BadDate;
    if (week_day_number == 0 or week_day_number > 7) return error.BadDate;
    if (counter > COUNTER_MAX) return error.BadCounter;
    const first: i32 = week_day_index(year, 1);
    const day: i32 = (@as(i32, week_number) - 1) * 7 + week_day_number - first;
    if (day < 1 or day > days_in_year(year)) return error.BadDate;
    return .{ .year = year, .day_of_year = @intCast(day), .counter = counter, .channel = channel };
}

/// A version text: `YEAR.wWEEK.dDAY.LN-CHANNEL`, then an optional `+META`.
pub fn parse(text: []const u8) Error!Version {
    if (text.len == 0 or text.len > BYTES_MAX) return error.BadFormat;
    var main = text;
    if (std.mem.cutScalar(u8, text, '+')) |cut| {
        main, const meta = cut;
        if (!meta_valid(meta)) return error.BadFormat;
    }
    const core, const channel_text = std.mem.cutScalarLast(u8, main, '-') orelse
        return error.BadFormat;
    const channel = std.meta.stringToEnum(Channel, channel_text) orelse return error.BadChannel;
    var parts: [4][]const u8 = undefined;
    var count: u32 = 0;
    var it = std.mem.splitScalar(u8, core, '.');
    while (it.next()) |part| {
        if (count == parts.len) return error.BadFormat;
        parts[count] = part;
        count += 1;
    }
    if (count != parts.len) return error.BadFormat;
    const year = try number(u16, parts[0]);
    const week_number = try marked('w', parts[1]);
    const week_day_number = try marked('d', parts[2]);
    const counter = try counter_of(parts[3]);
    return from_week(year, week_number, week_day_number, counter, channel);
}

/// A build's version: null for DEV, a local build that has no release version.
pub fn parse_build(text: []const u8) Error!?Version {
    if (std.mem.eql(u8, text, DEV)) return null;
    return try parse(text);
}

/// `YEAR.wWEEK.dDAY.LN-CHANNEL`, without META.
pub fn format(version: Version, w: *Writer) Writer.Error!void {
    const counter = counter_text(version.counter);
    try w.print("{d}.w{d}.d{d}.{s}-{t}", .{
        version.year,
        version.week(),
        version.week_day(),
        &counter,
        version.channel,
    });
}

/// The week of the year: 1 for the week that holds January 1, then one more at each
/// WEEK_START day, up to WEEKS_MAX.
pub fn week(version: Version) u8 {
    const first: u16 = week_day_index(version.year, 1);
    const result: u8 = @intCast(@divFloor(version.day_of_year - 1 + first, 7) + 1);
    std.debug.assert(result >= 1 and result <= WEEKS_MAX);
    return result;
}

/// The week day, 1 to 7, with WEEK_START as 1.
pub fn week_day(version: Version) u8 {
    return week_day_index(version.year, version.day_of_year) + 1;
}

/// The counter as text: a1 for 0, z9 for COUNTER_MAX.
pub fn counter_text(counter: u8) [2]u8 {
    std.debug.assert(counter <= COUNTER_MAX);
    return .{ 'a' + counter / COUNTER_DIGITS, '1' + counter % COUNTER_DIGITS };
}

/// The counter of the next build of the same day: a9 is followed by b1; z9 by none.
pub fn next_counter(counter: u8) error{CounterOverflow}!u8 {
    std.debug.assert(counter <= COUNTER_MAX);
    if (counter == COUNTER_MAX) return error.CounterOverflow;
    return counter + 1;
}

/// The version of the UTC day of `epoch_seconds`, build a1.
pub fn of_day(epoch_seconds: i64, channel: Channel) error{BadDate}!Version {
    if (epoch_seconds < 0) return error.BadDate;
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(epoch_seconds) };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day: u8 = @as(u8, month_day.day_index) + 1;
    return init(year_day.year, month_day.month.numeric(), day, 0, channel) catch error.BadDate;
}

/// The version of a new release of `channel` made at `epoch_seconds`: `head_tag` (the output of
/// `git describe --tags --exact-match`) when it is a release tag of that channel, `v` and a
/// version without META; else that UTC day with the next free build counter among `tags` (the
/// output of `git tag --list`, one tag per line).
pub fn next_release(
    epoch_seconds: i64,
    channel: Channel,
    head_tag: []const u8,
    tags: []const u8,
) error{ BadDate, CounterOverflow, TooManyTags }!Version {
    if (release_tag(std.mem.trim(u8, head_tag, " \t\r\n"), channel)) |version| return version;
    const today = try of_day(epoch_seconds, channel);
    var next: u16 = 0;
    var lines = std.mem.tokenizeAny(u8, tags, "\r\n");
    var count: u32 = 0;
    while (lines.next()) |line| {
        count += 1;
        if (count > TAGS_MAX) return error.TooManyTags;
        const version = release_tag(line, channel) orelse continue;
        if (version.year != today.year) continue;
        if (version.day_of_year != today.day_of_year) continue;
        next = @max(next, @as(u16, version.counter) + 1);
    }
    if (next > COUNTER_MAX) return error.CounterOverflow;
    var result = today;
    result.counter = @intCast(next);
    return result;
}

/// The version of a release tag of `channel`: `v` and a version without META.
fn release_tag(tag: []const u8, channel: Channel) ?Version {
    const text = std.mem.cutPrefix(u8, tag, "v") orelse return null;
    if (std.mem.findScalar(u8, text, '+') != null) return null;
    const version = parse(text) catch return null;
    if (version.channel != channel) return null;
    return version;
}

/// The release order: the date (year, week, week day), then the counter. The channel and
/// META have no order.
pub fn order(a: Version, b: Version) std.math.Order {
    const keys_a = [_]u16{ a.year, a.day_of_year, a.counter };
    const keys_b = [_]u16{ b.year, b.day_of_year, b.counter };
    for (keys_a, keys_b) |key_a, key_b| {
        const result = std.math.order(key_a, key_b);
        if (result != .eq) return result;
    }
    return .eq;
}

/// Whether a build of `current` takes the release `latest` (update --check and --install): the
/// release is later, and of the build's own channel: stable takes stable, nightly takes nightly
/// (decision update-channels-stay-separate).
pub fn offers(current: Version, latest: Version) bool {
    return latest.channel == current.channel and latest.order(current) == .gt;
}

/// The week day of a day of the year, 0 to 6, with WEEK_START as 0.
fn week_day_index(year: u16, day_of_year: u16) u8 {
    const days = days_from_civil(year, 1, 1) + day_of_year - 1;
    // 1970-01-01, day 0, was a Thursday: index 3 when Monday is 0.
    const monday_based: i32 = @mod(days + 3, 7);
    const start: i32 = @backingInt(WEEK_START);
    return @intCast(@mod(monday_based - start, 7));
}

fn leap_year(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
}

fn days_in_year(year: u16) u16 {
    return if (leap_year(year)) 366 else 365;
}

fn days_in_month(year: u16, month: u8) u8 {
    std.debug.assert(month >= 1 and month <= 12);
    const february: u8 = if (leap_year(year)) 29 else 28;
    const days = [12]u8{ 31, february, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return days[month - 1];
}

/// The days from 1970-01-01 to the date. Algorithm `days_from_civil` from Howard Hinnant,
/// "chrono-Compatible Low-Level Date Algorithms" (howardhinnant.github.io/date_algorithms.html):
/// a closed form for the proleptic Gregorian calendar, with no table and no loop.
fn days_from_civil(year: u16, month: u8, day: u8) i32 {
    const y: i32 = @as(i32, year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const month_from_march: i32 = @mod(@as(i32, month) + 9, 12);
    const day_of_year = @divFloor(153 * month_from_march + 2, 5) + @as(i32, day) - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

/// Digits without a leading zero, at most 5 of them.
fn number(comptime T: type, text: []const u8) Error!T {
    if (text.len == 0 or text.len > 5) return error.BadFormat;
    if (text[0] == '0') return error.BadFormat;
    var value: u32 = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.BadFormat;
        value = value * 10 + (byte - '0');
    }
    return std.math.cast(T, value) orelse error.BadDate;
}

/// `w49` or `d3`: the mark and a number of at most 2 digits without a leading zero.
fn marked(mark: u8, text: []const u8) Error!u8 {
    if (text.len < 2 or text.len > 3 or text[0] != mark) return error.BadFormat;
    return number(u8, text[1..]);
}

fn counter_of(text: []const u8) Error!u8 {
    if (text.len != 2) return error.BadCounter;
    if (text[0] < 'a' or text[0] > 'z') return error.BadCounter;
    if (text[1] < '1' or text[1] > '9') return error.BadCounter;
    return (text[0] - 'a') * COUNTER_DIGITS + (text[1] - '1');
}

fn meta_valid(meta: []const u8) bool {
    if (meta.len == 0) return false;
    for (meta) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.') return false;
    }
    return true;
}

const testing = std.testing;

fn expect_text(expected: []const u8, version: Version) !void {
    var buffer: [BYTES_MAX]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try version.format(&w);
    try testing.expectEqualStrings(expected, w.buffered());
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: the user's example names 2026-12-02, a Wednesday" {
    try expect_text("2026.w49.d3.a1-nightly", try init(2026, 12, 2, 0, .nightly));
    const parsed = try parse("2026.w49.d3.a1-nightly");
    try testing.expectEqual(2026, parsed.year);
    try testing.expectEqual((try init(2026, 12, 2, 0, .nightly)).day_of_year, parsed.day_of_year);
    try testing.expectEqual(0, parsed.counter);
    try testing.expectEqual(Channel.nightly, parsed.channel);
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: week 1 holds January 1, d1 is Monday and starts a new week" {
    // 2026-01-01 is a Thursday; 2026-01-05 is the first Monday; 2026-12-31 is a Thursday.
    try expect_text("2026.w1.d4.a1-stable", try init(2026, 1, 1, 0, .stable));
    try expect_text("2026.w1.d7.a1-stable", try init(2026, 1, 4, 0, .stable));
    try expect_text("2026.w2.d1.a1-stable", try init(2026, 1, 5, 0, .stable));
    try expect_text("2026.w53.d4.a1-stable", try init(2026, 12, 31, 0, .stable));
    // 2027-01-01, a Friday, is in week 1 of 2027 and sorts after 2026-12-31.
    const new_year = try init(2027, 1, 1, 0, .stable);
    try expect_text("2027.w1.d5.a1-stable", new_year);
    try testing.expectEqual(.gt, new_year.order(try parse("2026.w53.d4.z9-stable")));
    try testing.expectError(error.BadDate, init(2026, 2, 29, 0, .stable));
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: a leap year that starts on a Sunday reaches week 54" {
    // 2040-01-01 is a Sunday: week 1 is that one day, and 2040-12-31, a Monday, is week 54.
    try expect_text("2040.w1.d7.a1-stable", try init(2040, 1, 1, 0, .stable));
    try expect_text("2040.w54.d1.a1-stable", try init(2040, 12, 31, 0, .stable));
    try testing.expectEqual(366, (try parse("2040.w54.d1.a1-stable")).day_of_year);
    try testing.expectError(error.BadDate, parse("2040.w54.d2.a1-stable"));
    try testing.expectError(error.BadDate, parse("2040.w55.d1.a1-stable"));
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: the counter goes from a9 to b1 and ends at z9" {
    const a9 = (try parse("2026.w49.d3.a9-stable")).counter;
    try testing.expectEqual(8, a9);
    const b1 = try next_counter(a9);
    try testing.expectEqualStrings("b1", &counter_text(b1));
    try testing.expectEqual(b1, (try parse("2026.w49.d3.b1-stable")).counter);
    const z9 = (try parse("2026.w49.d3.z9-stable")).counter;
    try testing.expectEqual(COUNTER_MAX, z9);
    try testing.expectError(error.CounterOverflow, next_counter(z9));
    try testing.expectError(error.BadCounter, init(2026, 12, 2, COUNTER_MAX + 1, .stable));
    try testing.expectError(error.BadCounter, parse("2026.w49.d3.a0-stable"));
    try testing.expectError(error.BadCounter, parse("2026.w49.d3.z10-stable"));
    try testing.expectError(error.BadCounter, parse("2026.w49.d3.A1-stable"));
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: a bad channel is refused" {
    try testing.expectError(error.BadChannel, parse("2026.w49.d3.a1-beta"));
    try testing.expectError(error.BadChannel, parse("2026.w49.d3.a1-Nightly"));
    try testing.expectError(error.BadChannel, parse("2026.w49.d3.a1-"));
    try testing.expectError(error.BadFormat, parse("2026.w49.d3.a1"));
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: the order of builds of one day, across a week edge and of w9 and w10" {
    const a9 = try parse("2026.w49.d3.a9-nightly");
    const b1 = try parse("2026.w49.d3.b1-nightly");
    try testing.expectEqual(std.math.Order.lt, a9.order(b1));
    try testing.expectEqual(std.math.Order.gt, b1.order(a9));
    // Sunday 2026-12-06 (w49.d7) comes before Monday 2026-12-07 (w50.d1).
    const sunday = try parse("2026.w49.d7.z9-nightly");
    const monday = try parse("2026.w50.d1.a1-nightly");
    try testing.expectEqual(std.math.Order.lt, sunday.order(monday));
    // w9 before w10 by number, though "w10" sorts before "w9" as text.
    const week_9 = try parse("2026.w9.d1.a1-stable");
    const week_10 = try parse("2026.w10.d1.a1-stable");
    try testing.expectEqual(std.math.Order.lt, week_9.order(week_10));
    try testing.expectEqual(std.math.Order.lt, std.mem.order(u8, "w10", "w9"));
    try testing.expectEqual(std.math.Order.eq, a9.order(try parse("2026.w49.d3.a9-stable")));
    // META has no order.
    const dirty = try parse("2026.w49.d3.a9-nightly+dirty");
    try testing.expectEqual(std.math.Order.eq, a9.order(dirty));
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: every day of 2023 to 2028 and 2040 has its own text, in date order" {
    const years = [_]u16{ 2023, 2024, 2025, 2026, 2027, 2028, 2040 };
    var previous: ?Version = null;
    var days: u32 = 0;
    for (years) |year| {
        for (1..13) |month_index| {
            const month: u8 = @intCast(month_index);
            for (1..days_in_month(year, month) + 1) |day_index| {
                const version = try init(year, month, @intCast(day_index), 0, .stable);
                var buffer: [BYTES_MAX]u8 = undefined;
                var w: Writer = .fixed(&buffer);
                try version.format(&w);
                // A text that two dates shared would parse back to one of them only.
                const parsed = try parse(w.buffered());
                try testing.expectEqual(year, parsed.year);
                try testing.expectEqual(version.day_of_year, parsed.day_of_year);
                if (previous) |before| try testing.expectEqual(.lt, before.order(parsed));
                previous = parsed;
                days += 1;
            }
        }
    }
    try testing.expectEqual(6 * 365 + 2 + 366, days);
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decisions lesson 150 and update-channels-stay-separate)
test "version: a build takes only a later release of its own channel" {
    const stable = try parse("2026.w49.d3.a1-stable");
    const later_stable = try parse("2026.w49.d4.a1-stable");
    const later_nightly = try parse("2026.w49.d4.a1-nightly");
    const nightly = try parse("2026.w49.d3.a1-nightly");
    try testing.expect(stable.offers(later_stable));
    try testing.expect(!stable.offers(later_nightly));
    try testing.expect(nightly.offers(later_nightly));
    try testing.expect(!nightly.offers(later_stable));
    try testing.expect(!later_stable.offers(stable));
    try testing.expect(!stable.offers(stable));
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/dry-lua.txt and dry-zig.txt
test "version: a new release takes the tag at HEAD, else the next free counter of the day" {
    // 2026-12-02 12:00 UTC: 20789 days after 1970-01-01.
    const noon: i64 = 20789 * 86400 + 12 * 3600;
    try testing.expectEqual(try init(2026, 12, 2, 0, .nightly), try of_day(noon, .nightly));
    const tags =
        \\v2026.w49.d3.a1-nightly
        \\v2026.w49.d3.a9-nightly
        \\v2026.w49.d3.c4-stable
        \\v2026.w49.d2.d1-nightly
        \\v2026.w49.d3.e1-nightly+dirty
        \\not-a-tag
        \\
    ;
    try expect_text("2026.w49.d3.b1-nightly", try next_release(noon, .nightly, "", tags));
    try expect_text("2026.w49.d3.c5-stable", try next_release(noon, .stable, "", tags));
    try expect_text("2026.w49.d3.a1-stable", try next_release(noon, .stable, "", ""));
    // The tag at HEAD wins when it is of the channel; a tag of the other channel does not.
    const head = "v2026.w48.d1.a3-nightly\n";
    try expect_text("2026.w48.d1.a3-nightly", try next_release(noon, .nightly, head, tags));
    try expect_text("2026.w49.d3.c5-stable", try next_release(noon, .stable, head, tags));
    try testing.expectError(
        error.CounterOverflow,
        next_release(noon, .stable, "", "v2026.w49.d3.z9-stable"),
    );
    try testing.expectError(error.BadDate, of_day(-1, .stable));
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "version: a pair that names no day, a leading zero and a missing letter are refused" {
    // 2026.w1.d1 is 2025-12-29; 2026 ends on Thursday of week 53.
    try testing.expectError(error.BadDate, parse("2026.w1.d1.a1-nightly"));
    try testing.expectError(error.BadDate, parse("2026.w53.d5.a1-nightly"));
    try testing.expectError(error.BadDate, parse("2026.w54.d1.a1-nightly"));
    try testing.expectError(error.BadDate, parse("2026.w2.d8.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("02026.w49.d3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.w049.d3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.w09.d3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.w49.d03.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.w0.d3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.49.d3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.w49.3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.m12.w49.d3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("v2026.w49.d3.a1-nightly"));
    try testing.expectError(error.BadFormat, parse("2026.w49.d3.a1-nightly+"));
    try testing.expectError(error.BadFormat, parse("2026.w49.d3.a1-nightly+a-b"));
    try testing.expectError(error.BadFormat, parse("1.2.3"));
    const meta = try parse("2026.w49.d3.a1-nightly+dirty.1");
    try expect_text("2026.w49.d3.a1-nightly", meta);
    try testing.expectEqual(null, try parse_build(DEV));
    try testing.expectError(error.BadChannel, parse_build("0.0.0-dev"));
}
