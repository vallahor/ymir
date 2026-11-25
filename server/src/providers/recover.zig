//! The recovery of a failed provider request, as the reference harness does it (its
//! `docs/harness.md`, "Retries"): the failure's class, the wait before the next send and the
//! text that says why a call stopped. A series of retries waits 2, 4, 8 and 16 s with ±20 %
//! jitter, or the server's retry-after as it is, and stops after its count or RETRY_SPAN_MS.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const FailClass = types.FailClass;

/// The most retries of a transient failure in a series.
pub const RETRY_MAX: u32 = 4;
pub const RETRY_BASE_MS: u32 = 2_000;
/// The longest wait: a longer retry-after (a quota that resets in hours) ends the series.
pub const RETRY_CAP_MS: u32 = 60_000;
/// A series of retries stops after this long, whatever its count.
pub const RETRY_SPAN_MS: u32 = 5 * 60_000;
/// The retries of a refused login, after its renewal (a subscription refuses for a moment
/// at times).
pub const AUTH_RETRIES: u32 = 2;
/// The most response headers read for the limits.
pub const HEADERS_MAX: u32 = 256;

/// What the response head of a failure says.
pub const Limits = struct {
    /// The server's retry-after in milliseconds; 0: none.
    wait_ms: u32 = 0,
    /// A usage limit's reset in Unix milliseconds; 0: none.
    reset_ms: i64 = 0,
    /// The plan's usage limit refused the request (Anthropic's unified window `rejected`).
    limited: bool = false,
};

/// The limits of a failed response (`status` 400 or more; a good answer carries the same
/// headers): `retry-after-ms`, else `retry-after` in seconds; a retry-after over RETRY_CAP_MS
/// resets then; Anthropic's unified window `rejected` with its reset in Unix seconds.
pub fn limits_of(status: u16, headers: *std.http.HeaderIterator, now_ms: i64) Limits {
    var limits: Limits = .{};
    if (status < 400) return limits;
    var wait_ms: f64 = 0;
    var wait_s: f64 = 0;
    var unified_reset_s: i64 = 0;
    var count: u32 = 0;
    while (headers.next()) |header| : (count += 1) {
        if (count == HEADERS_MAX) break;
        const name = header.name;
        const value = header.value;
        if (std.ascii.eqlIgnoreCase(name, "retry-after-ms")) {
            wait_ms = std.fmt.parseFloat(f64, value) catch 0;
        } else if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
            wait_s = std.fmt.parseFloat(f64, value) catch 0;
        } else if (std.ascii.eqlIgnoreCase(name, "anthropic-ratelimit-unified-status")) {
            limits.limited = std.mem.eql(u8, value, "rejected");
        } else if (std.ascii.eqlIgnoreCase(name, "anthropic-ratelimit-unified-reset")) {
            unified_reset_s = std.fmt.parseInt(i64, value, 10) catch 0;
        }
    }
    const wait = if (wait_ms > 0) wait_ms else if (wait_s > 0) wait_s * 1000 else 0;
    limits.wait_ms = @intFromFloat(std.math.clamp(wait, 0, std.math.maxInt(u32)));
    if (limits.wait_ms > RETRY_CAP_MS) limits.reset_ms = now_ms + limits.wait_ms;
    if (limits.limited and unified_reset_s > 0) limits.reset_ms = unified_reset_s * 1000;
    return limits;
}

/// The texts of a usage limit, in any provider's words (lower case).
const QUOTA_TEXTS = [_][]const u8{
    "insufficient_quota", "usage_limit",    "usage limit",
    "quota",              "credit balance", "billing",
    "spending limit",
};
/// The texts of a refused login or key (lower case).
const AUTH_TEXTS = [_][]const u8{
    "authentication_error", "invalid_api_key", "invalid x-api-key",
    "invalid_token",        "credential",      "token is expired",
    "token has expired",    "token expired",   "token_expired",
    "login has expired",    "oauth token",     "unauthorized",
};
/// The texts of a passing failure (lower case).
const TRANSIENT_TEXTS = [_][]const u8{
    "overloaded",    "rate limit",   "rate_limit",     "too many requests", "temporarily",
    "timed out",     "timeout",      "connection",     "network",           "no answer",
    "reset by peer", "server error", "internal error", "try again",         "unavailable",
    "stream ended",  "fetch failed", "unexpected eof", "api_error",
};

/// The transfer failures (`curl: (N)`, see transport `transfer_text`) that pass.
const CURL_TRANSIENT_CODES = [_][]const u8{
    "curl: (6)",  "curl: (7)",  "curl: (16)", "curl: (18)", "curl: (28)",
    "curl: (35)", "curl: (52)", "curl: (55)", "curl: (56)", "curl: (92)",
};

/// The class of an HTTP failure from its status, its body and its limits. A status alone says
/// little: a 401 can be a passing refusal of a subscription, a 429 a rate limit or a spent plan.
pub fn classify(
    scratch: Allocator,
    status: u16,
    body: []const u8,
    limits: Limits,
) Allocator.Error!FailClass {
    const lower = try std.ascii.allocLowerString(scratch, body);
    // A full context is folding's work, not a retry.
    if (context_full(lower)) return .permanent;
    if (limits.limited or has_any(lower, &QUOTA_TEXTS)) return .quota;
    if (status == 429 and limits.wait_ms > RETRY_CAP_MS) return .quota;
    if (status == 401 or has_any(lower, &AUTH_TEXTS)) return .auth;
    if (retryable(status, lower)) return .transient;
    return .permanent;
}

fn context_full(lower: []const u8) bool {
    if (std.mem.find(u8, lower, "context") == null) return false;
    return has_any(lower, &.{ "too long", "exceed", "maximum" });
}

fn retryable(status: u16, lower: []const u8) bool {
    switch (status) {
        408, 409, 425, 429, 500, 502, 503, 504, 520...529 => return true,
        else => {},
    }
    // libcurl's own transfer failures: DNS, connect, TLS, a connection cut mid-answer.
    if (has_any(lower, &CURL_TRANSIENT_CODES)) return true;
    // The request itself is wrong.
    if (status >= 400 and status < 500) return false;
    return has_any(lower, &TRANSIENT_TEXTS);
}

/// An optional request feature that a model can refuse with a 400: its requests then go without
/// it (`refused_feature`).
pub const Feature = enum { prompt_cache_key, strict_tools };
pub const Features = std.EnumSet(Feature);

/// The words of a 400 that refuses strict tools: strict mode, its grammar or the union types of a
/// schema, in any case.
const STRICT_TEXTS = [_][]const u8{ "strict", "grammar", "union types" };

/// The words of a 400 that refuses the cache key, case-sensitive.
const CACHE_KEY_TEXT = "prompt_cache_key";

/// The longest word of a refusal, in bytes: a `Scan` keeps one byte less of the bytes before a
/// chunk, so a word cut between two chunks is found.
const REFUSAL_TEXT_BYTES_MAX = CACHE_KEY_TEXT.len;

comptime {
    for (STRICT_TEXTS) |needle| assert(needle.len <= REFUSAL_TEXT_BYTES_MAX);
}

/// The error body bytes that a `Scan` reads for the refused features. The text of a longer body
/// is not known: it names no feature.
pub const ERROR_SCAN_BYTES_MAX: u32 = 16 * 1024 * 1024;

/// The feature that a failure refuses, of those that the model did not refuse yet; null: none.
/// Only a 400 refuses: the cache key when its text names `prompt_cache_key`, else strict tools
/// when it names strict mode, the grammar or union types.
pub fn refused_feature(status: u16, text: []const u8, refused: Features) ?Feature {
    return first_refusal(status, named_features(text), refused);
}

/// The features that `text` names: the cache key, strict tools (`refused_feature`).
pub fn named_features(text: []const u8) Features {
    var named: Features = .empty;
    if (std.mem.find(u8, text, CACHE_KEY_TEXT) != null) named.insert(.prompt_cache_key);
    for (STRICT_TEXTS) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) named.insert(.strict_tools);
    }
    return named;
}

/// The feature that a failure whose body names `named` refuses, of those that the model did
/// not refuse yet: only a 400 refuses, the cache key first, then strict tools; null: none.
pub fn first_refusal(status: u16, named: Features, refused: Features) ?Feature {
    if (status != 400) return null;
    const open = named.differenceWith(refused);
    if (open.contains(.prompt_cache_key)) return .prompt_cache_key;
    if (open.contains(.strict_tools)) return .strict_tools;
    return null;
}

/// The features that a body names, as its chunks come (`named_features` on the whole body).
pub const Scan = struct {
    named: Features = .empty,
    /// The last bytes before the next chunk: a word can start there.
    tail: [REFUSAL_TEXT_BYTES_MAX - 1]u8 = undefined,
    tail_len: u8 = 0,

    pub fn push(scan: *Scan, chunk: []const u8) void {
        scan.named.setUnion(named_features(chunk));
        // A word cut by the chunk start begins in the tail and ends in the chunk's first bytes.
        var joint: [2 * (REFUSAL_TEXT_BYTES_MAX - 1)]u8 = undefined;
        const head = chunk[0..@min(chunk.len, REFUSAL_TEXT_BYTES_MAX - 1)];
        @memcpy(joint[0..scan.tail_len], scan.tail[0..scan.tail_len]);
        @memcpy(joint[scan.tail_len..][0..head.len], head);
        const joined = joint[0 .. scan.tail_len + head.len];
        scan.named.setUnion(named_features(joined));
        // The new tail: the last bytes of all the chunks so far.
        const last = if (chunk.len >= scan.tail.len) chunk else joined;
        const kept = last[last.len - @min(last.len, scan.tail.len) ..];
        @memcpy(scan.tail[0..kept.len], kept);
        scan.tail_len = @intCast(kept.len);
    }
};

fn has_any(lower: []const u8, keys: []const []const u8) bool {
    for (keys) |key| {
        if (std.mem.find(u8, lower, key) != null) return true;
    }
    return false;
}

/// A usage limit's reset in Unix milliseconds; 0: unknown. The headers' reset, else the error
/// body's `resets_at` (Unix seconds) or `resets_in_seconds` (OpenAI's Codex plans), in `error`
/// or at the top.
pub fn quota_reset(scratch: Allocator, body: []const u8, reset_ms: i64, now_ms: i64) i64 {
    if (reset_ms > 0) return reset_ms;
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, trimmed, .{}) catch
        return 0;
    if (parsed != .object) return 0;
    const nested = parsed.object.get("error");
    const objects = [_]?std.json.Value{ nested, parsed };
    for (objects) |candidate| {
        const object = candidate orelse continue;
        if (object != .object) continue;
        if (seconds_of(object.object.get("resets_at"))) |at| return at * 1000;
        if (seconds_of(object.object.get("resets_in_seconds"))) |in| return now_ms + in * 1000;
    }
    return 0;
}

/// A positive whole number of seconds from a JSON number or numeric string; null: none.
fn seconds_of(value: ?std.json.Value) ?i64 {
    const seconds: f64 = switch (value orelse return null) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .string, .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    // Past the year 9999 is no reset.
    if (seconds <= 0 or seconds > 253_402_300_799) return null;
    return @intFromFloat(seconds);
}

/// The wait before retry `attempt` (from 1): the server's retry-after as it is, else
/// RETRY_BASE_MS doubling to RETRY_CAP_MS with ±20 % jitter (`random` in [0, 1)), so runs that
/// failed together do not come back together.
pub fn delay_ms(attempt: u32, wait_ms: u32, random: f64) u32 {
    assert(attempt > 0);
    assert(random >= 0 and random < 1);
    if (wait_ms > 0) return wait_ms;
    const shift: u5 = @intCast(@min(attempt - 1, 16));
    const base: u64 = @min(@as(u64, RETRY_BASE_MS) << shift, RETRY_CAP_MS);
    const jittered: f64 = @as(f64, @floatFromInt(base)) * (0.8 + 0.4 * random);
    return @max(1, @as(u32, @intFromFloat(jittered)));
}

/// The state of one series of retries: the failures in a row sent again.
pub const Series = struct {
    /// The retries spent.
    attempt: u32 = 0,
    /// The class of the series' last failure.
    class: FailClass = .transient,
    /// The monotonic time of the series' first failure.
    since_ns: u64 = 0,

    pub const Step = union(enum) {
        /// Send again after `delay_ms`: retry `attempt` of `max`.
        retry: struct { attempt: u32, max: u32, delay_ms: u32 },
        /// The call ends with the failure; `exhausted`: a retryable series spent its budget.
        end: struct { exhausted: bool },
    };

    /// The next step after a failure of `class`. `may_retry`: the class may be sent again at
    /// all (auth: a login that renews; transient: not a login without a renewal strategy).
    pub fn next(
        series: *Series,
        class: FailClass,
        wait_ms: u32,
        may_retry: bool,
        now_ns: u64,
        random: f64,
    ) Step {
        series.class = class;
        const limit: u32 = switch (class) {
            .permanent, .quota => return .{ .end = .{ .exhausted = false } },
            .auth => AUTH_RETRIES,
            .transient => RETRY_MAX,
        };
        if (!may_retry) return .{ .end = .{ .exhausted = false } };
        if (series.attempt == 0) series.since_ns = now_ns;
        const spent_ms = (now_ns -| series.since_ns) / std.time.ns_per_ms;
        if (series.attempt >= limit or wait_ms > RETRY_CAP_MS or spent_ms >= RETRY_SPAN_MS) {
            return .{ .end = .{ .exhausted = true } };
        }
        series.attempt += 1;
        return .{ .retry = .{
            .attempt = series.attempt,
            .max = limit,
            .delay_ms = delay_ms(series.attempt, wait_ms, random),
        } };
    }
};

/// The failed call's error: the provider's text first (the host's end causes match it), then
/// the class in words the parent and the user read; `message` alone where the class adds none.
pub fn explain(
    arena: Allocator,
    message: []const u8,
    class: FailClass,
    tried: u32,
    reset_ms: i64,
    now_ms: i64,
) Allocator.Error![]const u8 {
    var reset_buffer: [RESET_TEXT_BYTES]u8 = undefined;
    return switch (class) {
        .transient => if (tried > 0)
            arena.print("{s} [transient: gave up after {d} retries]", .{ message, tried })
        else
            message,
        .auth => if (tried > 0)
            arena.print("{s} [auth: refused after a login refresh and {d} retries]", .{
                message,
                tried,
            })
        else
            arena.print("{s} [auth: the login or key was refused; sign in again or " ++
                "check the key]", .{message}),
        .quota => if (reset_ms > 0)
            arena.print("{s} [quota: usage limit reached, resets {s}]", .{
                message,
                reset_text(&reset_buffer, reset_ms, now_ms),
            })
        else
            arena.print("{s} [quota: usage limit reached]", .{message}),
        .permanent => message,
    };
}

pub const RESET_TEXT_BYTES = 64;

/// "2026-11-13 15:00 UTC (in 2 h 13 min)" for the Unix milliseconds `ms`.
pub fn reset_text(buffer: *[RESET_TEXT_BYTES]u8, ms: i64, now_ms: i64) []const u8 {
    const seconds: u64 = @intCast(@max(0, @divFloor(ms, 1000)));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    const left_min: i64 = @divFloor(@max(0, ms - now_ms), 60_000);
    const date = std.mem.print(buffer, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC ", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    }) catch unreachable;
    const rest = buffer[date.len..];
    const left = if (left_min >= 60)
        std.mem.print(rest, "(in {d} h {d} min)", .{ @divFloor(left_min, 60), @mod(left_min, 60) })
    else
        std.mem.print(rest, "(in {d} min)", .{left_min});
    return buffer[0 .. date.len + (left catch unreachable).len];
}

const testing = std.testing;

fn limits_of_text(status: u16, head: []const u8, now_ms: i64) Limits {
    var headers: std.http.HeaderIterator = .init(head);
    return limits_of(status, &headers, now_ms);
}

test "recover: retry-after-ms wins over retry-after; a long wait resets; a good answer has none" {
    const now: i64 = 1_000_000;
    const both = "HTTP/1.1 429 x\r\nRetry-After: 3\r\nretry-after-ms: 1500\r\n\r\n";
    try testing.expectEqual(@as(u32, 1500), limits_of_text(429, both, now).wait_ms);
    const seconds = "HTTP/1.1 429 x\r\nretry-after: 2.5\r\n\r\n";
    const short = limits_of_text(429, seconds, now);
    try testing.expectEqual(@as(u32, 2500), short.wait_ms);
    try testing.expectEqual(@as(i64, 0), short.reset_ms);
    // Over the cap: the reset is now plus the wait.
    const long = limits_of_text(429, "HTTP/1.1 429 x\r\nretry-after: 3600\r\n\r\n", now);
    try testing.expectEqual(@as(u32, 3_600_000), long.wait_ms);
    try testing.expectEqual(now + 3_600_000, long.reset_ms);
    // A date or a word is no wait.
    const date = "HTTP/1.1 503 x\r\nretry-after: Wed, 21 Oct 2015 07:28:00 GMT\r\n\r\n";
    try testing.expectEqual(@as(u32, 0), limits_of_text(503, date, now).wait_ms);
    // A good answer's headers say nothing.
    try testing.expectEqual(@as(u32, 0), limits_of_text(200, both, now).wait_ms);
}

test "recover: a 400 that names strict mode, its grammar or union types refuses strict tools" {
    const none: Features = .empty;
    const unions = "HTTP 400: Schemas contains too many parameters with union types " ++
        "(22 parameters with type arrays or anyOf).";
    try testing.expectEqual(Feature.strict_tools, refused_feature(400, unions, none).?);
    const mode = "HTTP 400: Strict mode is not supported for this model.";
    try testing.expectEqual(Feature.strict_tools, refused_feature(400, mode, none).?);
    const grammar = "HTTP 400: The compiled Grammar is too large.";
    try testing.expectEqual(Feature.strict_tools, refused_feature(400, grammar, none).?);
    // Another 400 text, another status, or a model that refused strict tools already.
    try testing.expect(refused_feature(400, "HTTP 400: prompt is too long", none) == null);
    try testing.expect(refused_feature(529, "HTTP 529: Overloaded: strict", none) == null);
    try testing.expect(refused_feature(400, unions, .initOne(.strict_tools)) == null);
}

test "recover: a 400 that names prompt_cache_key refuses the cache key, before strict tools" {
    const none: Features = .empty;
    const unknown = "HTTP 400: Unknown parameter: 'prompt_cache_key'.";
    try testing.expectEqual(Feature.prompt_cache_key, refused_feature(400, unknown, none).?);
    // Another 400 text, another status, another case, or a model that refused it already.
    const other = "HTTP 400: Unsupported parameter: 'temperature'";
    try testing.expect(refused_feature(400, other, none) == null);
    try testing.expect(refused_feature(500, "HTTP 500: prompt_cache_key", none) == null);
    const upper = "HTTP 400: Unknown parameter: 'PROMPT_CACHE_KEY'.";
    try testing.expect(refused_feature(400, upper, none) == null);
    try testing.expect(refused_feature(400, unknown, .initOne(.prompt_cache_key)) == null);
    // A text that names both: the cache key first, then strict tools.
    const both = "HTTP 400: prompt_cache_key is not supported with strict tools";
    try testing.expectEqual(Feature.prompt_cache_key, refused_feature(400, both, none).?);
    const key_refused: Features = .initOne(.prompt_cache_key);
    try testing.expectEqual(Feature.strict_tools, refused_feature(400, both, key_refused).?);
}

test "recover: a scan finds a refusal word cut between chunks, as on the whole body" {
    const body = "{\"error\":{\"message\":\"Unsupported parameter.\"," ++
        "\"param\":\"prompt_cache_key\",\"other\":\"tools[0].STRICT\"}}";
    try testing.expectEqual(Features.full, named_features(body));
    // Every cut in two, and one byte a chunk.
    for (0..body.len + 1) |cut| {
        var scan: Scan = .{};
        scan.push(body[0..cut]);
        scan.push(body[cut..]);
        try testing.expectEqual(Features.full, scan.named);
    }
    var bytes: Scan = .{};
    for (0..body.len) |at| bytes.push(body[at..][0..1]);
    try testing.expectEqual(Features.full, bytes.named);
    // A word cut by bytes that do not join it names nothing.
    var apart: Scan = .{};
    apart.push("prompt_cache");
    apart.push("-key stri");
    apart.push(" ct");
    try testing.expectEqual(Features.empty, apart.named);
}

test "recover: the unified window rejected is a usage limit with its reset in seconds" {
    const rejected = "HTTP/1.1 429 x\r\nanthropic-ratelimit-unified-status: rejected\r\n" ++
        "anthropic-ratelimit-unified-reset: 1800000000\r\n\r\n";
    const limits = limits_of_text(429, rejected, 0);
    try testing.expect(limits.limited);
    try testing.expectEqual(@as(i64, 1_800_000_000_000), limits.reset_ms);
    const allowed = "HTTP/1.1 429 x\r\nanthropic-ratelimit-unified-status: allowed\r\n" ++
        "anthropic-ratelimit-unified-reset: 1800000000\r\n\r\n";
    const other = limits_of_text(429, allowed, 0);
    try testing.expect(!other.limited);
    try testing.expectEqual(@as(i64, 0), other.reset_ms);
}

test "recover: each class from status, text and limits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { status: u16, body: []const u8, limits: Limits = .{}, class: FailClass };
    const cases = [_]Case{
        .{ .status = 503, .body = "{\"error\":{\"message\":\"busy\"}}", .class = .transient },
        .{ .status = 529, .body = "Overloaded", .class = .transient },
        .{ .status = 429, .body = "slow", .limits = .{ .wait_ms = 2000 }, .class = .transient },
        .{ .status = 429, .body = "slow down", .limits = .{ .wait_ms = 61_000 }, .class = .quota },
        .{ .status = 429, .body = "x", .limits = .{ .limited = true }, .class = .quota },
        .{ .status = 429, .body = "Usage limit reached", .class = .quota },
        .{ .status = 400, .body = "Your credit balance is too low", .class = .quota },
        .{ .status = 401, .body = "{\"error\":{\"message\":\"x\"}}", .class = .auth },
        .{ .status = 403, .body = "OAuth token has expired", .class = .auth },
        .{ .status = 400, .body = "invalid_request_error: bad field", .class = .permanent },
        .{ .status = 404, .body = "not found", .class = .permanent },
        .{ .status = 400, .body = "prompt is too long: context exceeds", .class = .permanent },
        // A 4xx never passes by its words; a 5xx outside the list does.
        .{ .status = 418, .body = "try again", .class = .permanent },
        .{ .status = 501, .body = "temporarily off", .class = .transient },
        .{ .status = 501, .body = "not implemented", .class = .permanent },
    };
    for (cases) |case| {
        const class = try classify(arena, case.status, case.body, case.limits);
        try testing.expectEqual(case.class, class);
    }
}

test "recover: a quota reset comes from the headers, else resets_at, else resets_in_seconds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 5_000;
    try testing.expectEqual(@as(i64, 9), quota_reset(arena, "{\"resets_at\":1}", 9, now));
    const at = "{\"error\":{\"type\":\"usage_limit_reached\",\"resets_at\":1800000000}}";
    try testing.expectEqual(@as(i64, 1_800_000_000_000), quota_reset(arena, at, 0, now));
    const in = "{\"resets_in_seconds\":\"120\"}";
    try testing.expectEqual(now + 120_000, quota_reset(arena, in, 0, now));
    try testing.expectEqual(@as(i64, 0), quota_reset(arena, "{\"resets_at\":-3}", 0, now));
    try testing.expectEqual(@as(i64, 0), quota_reset(arena, "not json", 0, now));
}

test "recover: the waits double from 2 s with 20 % jitter; a retry-after is taken as it is" {
    const bases = [_]u32{ 2000, 4000, 8000, 16_000, 32_000, 60_000, 60_000 };
    for (bases, 1..) |base, attempt| {
        const index: u32 = @intCast(attempt);
        try testing.expectEqual(base * 8 / 10, delay_ms(index, 0, 0));
        try testing.expectEqual(base, delay_ms(index, 0, 0.5));
        try testing.expect(delay_ms(index, 0, 0.999_999) <= base * 12 / 10);
    }
    try testing.expectEqual(@as(u32, 1500), delay_ms(1, 1500, 0.9));
}

test "recover: a series ends on its count, its span or a long wait; quota and permanent at once" {
    var transient: Series = .{};
    for (1..RETRY_MAX + 1) |attempt| {
        const step = transient.next(.transient, 0, true, 0, 0.5);
        try testing.expectEqual(@as(u32, @intCast(attempt)), step.retry.attempt);
        try testing.expectEqual(RETRY_MAX, step.retry.max);
    }
    try testing.expect(transient.next(.transient, 0, true, 0, 0.5).end.exhausted);
    var auth: Series = .{};
    _ = auth.next(.auth, 0, true, 0, 0.5).retry;
    _ = auth.next(.auth, 0, true, 0, 0.5).retry;
    try testing.expect(auth.next(.auth, 0, true, 0, 0.5).end.exhausted);
    // The span: the first failure starts it.
    var span: Series = .{};
    _ = span.next(.transient, 0, true, 7, 0.5).retry;
    const late = 7 + @as(u64, RETRY_SPAN_MS) * std.time.ns_per_ms;
    try testing.expect(span.next(.transient, 0, true, late, 0.5).end.exhausted);
    var long: Series = .{};
    try testing.expect(long.next(.transient, RETRY_CAP_MS + 1, true, 0, 0.5).end.exhausted);
    var once: Series = .{};
    try testing.expect(!once.next(.quota, 0, true, 0, 0.5).end.exhausted);
    try testing.expect(!once.next(.permanent, 0, true, 0, 0.5).end.exhausted);
    // A key of the user's own or a login with no strategy: no retry, not exhausted.
    try testing.expect(!once.next(.auth, 0, false, 0, 0.5).end.exhausted);
    try testing.expect(!once.next(.transient, 0, false, 0, 0.5).end.exhausted);
    try testing.expectEqual(@as(u32, 0), once.attempt);
}

test "recover: the error keeps the provider's text and ends with the class" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_763_900_000_000; // 2025-11-23 12:13:20 UTC
    try testing.expectEqualStrings(
        "HTTP 429: limit [quota: usage limit reached, resets 2025-11-23 14:26 UTC (in 2 h 13 min)]",
        try explain(arena, "HTTP 429: limit", .quota, 0, now + 133 * 60_000, now),
    );
    try testing.expectEqualStrings(
        "x [quota: usage limit reached]",
        try explain(arena, "x", .quota, 0, 0, now),
    );
    try testing.expectEqualStrings(
        "x [transient: gave up after 4 retries]",
        try explain(arena, "x", .transient, 4, 0, now),
    );
    try testing.expectEqualStrings("x", try explain(arena, "x", .transient, 0, 0, now));
    try testing.expectEqualStrings(
        "x [auth: refused after a login refresh and 2 retries]",
        try explain(arena, "x", .auth, 2, 0, now),
    );
    try testing.expectEqualStrings(
        "x [auth: the login or key was refused; sign in again or check the key]",
        try explain(arena, "x", .auth, 0, 0, now),
    );
    try testing.expectEqualStrings("x", try explain(arena, "x", .permanent, 3, 0, now));
    var buffer: [RESET_TEXT_BYTES]u8 = undefined;
    try testing.expectEqualStrings(
        "2025-11-23 12:20 UTC (in 6 min)",
        reset_text(&buffer, now + 400_000, now),
    );
}
