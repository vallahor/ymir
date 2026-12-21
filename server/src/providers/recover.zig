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
    "overloaded",           "rate limit",         "rate_limit",      "too many requests",
    "temporarily",          "timed out",          "timeout",         "connection",
    "network",              "no answer",          "reset by peer",   "server error",
    "server_error",         "internal error",     "try again",       "unavailable",
    "stream ended",         "fetch failed",       "unexpected eof",  "api_error",
    "malformed_response",   "malformed response", "upstream sse",    "upstream_sse",
    "ssl handshake failed", "http 525",           "too many tokens", "rate increase",
    "rate-increase",        "rate_increase",
};

/// Exact, word-bounded payload-size error markers (lower case).
const REQUEST_TOO_LARGE_TEXTS = [_][]const u8{
    "request_too_large",
    "request too large",
    "payload too large",
    "request entity too large",
    "entity too large",
    "content too large",
};

/// The libcurl transfer error codes that pass as transient failures, as in the reference
/// (`src/agent_core/recover.odin:224-227` at `a0301b53d`).
pub const TransientCurlCode = enum(u8) {
    could_not_resolve_host = 6,
    could_not_connect = 7,
    http2 = 16,
    partial_file = 18,
    operation_timedout = 28,
    ssl_connect_error = 35,
    empty_reply = 52,
    send_error = 55,
    recv_error = 56,
    http2_stream = 92,
};

comptime {
    assert(@sizeOf(TransientCurlCode) == 1);
    assert(std.enums.values(TransientCurlCode).len == 10);
}

const CURL_PREFIX = "curl: (";
/// The most `curl: (` markers scanned in one failure body.
const CURL_MARKERS_MAX: u32 = 64;

/// The transient libcurl code named by `curl: (N)` in `lower`, or null.
pub fn transient_curl_code(lower: []const u8) ?TransientCurlCode {
    var rest = lower;
    for (0..CURL_MARKERS_MAX) |_| {
        const start = std.mem.find(u8, rest, CURL_PREFIX) orelse return null;
        rest = rest[start + CURL_PREFIX.len ..];
        assert(rest.len < lower.len);
        const close = std.mem.findScalar(u8, rest, ')') orelse return null;
        if (parse_transient_curl_code(rest[0..close])) |code| return code;
    }
    return null;
}

fn parse_transient_curl_code(digits: []const u8) ?TransientCurlCode {
    if (digits.len == 0 or digits.len > 3 or digits[0] == '0') return null;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    const value = std.fmt.parseInt(u8, digits, 10) catch return null;
    return std.enums.fromInt(TransientCurlCode, value);
}

/// The class of an HTTP failure from its status, its body and its limits. A status alone says
/// little: a 401 can be a passing refusal of a subscription, a 429 a rate limit or a spent plan.
pub fn classify(
    scratch: Allocator,
    status: u16,
    body: []const u8,
    limits: Limits,
) Allocator.Error!FailClass {
    const lower = try std.ascii.allocLowerString(scratch, body);
    // A full context or oversized payload is never retried.
    if (context_full(lower) or is_request_too_large(status, lower)) return .permanent;
    if (limits.limited or has_any(lower, &QUOTA_TEXTS)) return .quota;
    if (status == 429 and limits.wait_ms > RETRY_CAP_MS) return .quota;
    if (status == 401 or has_any(lower, &AUTH_TEXTS)) return .auth;
    if (retryable(status, lower)) return .transient;
    return .permanent;
}

/// True when `status` is 413 or `body` carries a word-bounded provider payload-size marker.
/// Loose substrings inside identifiers or unrelated prose (e.g. `my_request_too_large_flag`
/// or `"the file is too large"`) do not match.
pub fn is_request_too_large(status: u16, body: []const u8) bool {
    if (status == 413) return true;
    for (REQUEST_TOO_LARGE_TEXTS) |needle| {
        if (has_word_bounded_ci(body, needle)) return true;
    }
    return false;
}

/// True when `text` matches a transient failure marker without matching permanent context or
/// payload-size limits. Zero-allocation, case-insensitive check for stream error events.
pub fn is_transient_text(text: []const u8) bool {
    if (text.len == 0) return false;
    if (context_full_ci(text) or is_request_too_large(0, text)) return false;
    if (transient_curl_code_ci(text) != null) return true;
    for (TRANSIENT_TEXTS) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) return true;
    }
    return false;
}

fn is_ident_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn has_word_bounded_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var offset: usize = 0;
    while (offset + needle.len <= haystack.len) {
        const rel = std.ascii.findIgnoreCase(haystack[offset..], needle) orelse return false;
        const start = offset + rel;
        const end = start + needle.len;
        const left_ok = start == 0 or !is_ident_byte(haystack[start - 1]);
        const right_ok = end == haystack.len or !is_ident_byte(haystack[end]);
        if (left_ok and right_ok) return true;
        offset = start + 1;
    }
    return false;
}

fn context_full(lower: []const u8) bool {
    if (std.mem.find(u8, lower, "context") == null) return false;
    return has_any(lower, &.{ "too long", "exceed", "maximum" });
}

fn context_full_ci(text: []const u8) bool {
    if (std.ascii.findIgnoreCase(text, "context") == null) return false;
    for ([_][]const u8{ "too long", "exceed", "maximum" }) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) return true;
    }
    return false;
}

fn transient_curl_code_ci(text: []const u8) ?TransientCurlCode {
    var rest = text;
    for (0..CURL_MARKERS_MAX) |_| {
        const start = std.ascii.findIgnoreCase(rest, CURL_PREFIX) orelse return null;
        rest = rest[start + CURL_PREFIX.len ..];
        const close = std.mem.findScalar(u8, rest, ')') orelse return null;
        if (parse_transient_curl_code(rest[0..close])) |code| return code;
    }
    return null;
}

fn retryable(status: u16, lower: []const u8) bool {
    switch (status) {
        408, 409, 425, 429, 500, 502, 503, 504, 520...529 => return true,
        else => {},
    }
    // libcurl's own transfer failures: DNS, connect, TLS, a connection cut mid-answer.
    if (transient_curl_code(lower) != null) return true;
    // The request itself is wrong.
    if (status >= 400 and status < 500) return false;
    return has_any(lower, &TRANSIENT_TEXTS);
}

/// An optional request feature that a model can refuse with a 400: its requests then go without
/// it (`refused_feature`).
pub const Feature = enum {
    prompt_cache_key,
    strict_tools,
    fast_mode,
    thinking_display,
    inline_tools,
    context_management,
    compaction,
};
pub const Features = std.EnumSet(Feature);

/// The words of a 400 that refuses strict tools: strict mode, its grammar or the union types of a
/// schema, in any case.
const STRICT_TEXTS = [_][]const u8{ "strict", "grammar", "union types" };

/// The words of a 400 that refuses the cache key, case-sensitive.
const CACHE_KEY_TEXT = "prompt_cache_key";
/// The words of a 400 that refuses fast mode (`speed` or `service_tier`), in any case.
const FAST_MODE_TEXTS = [_][]const u8{ "service_tier", "fast-mode", "fast mode", "\"speed\"" };
/// The words of a 400 that refuses a thinking display mode or its beta header, in any case.
const THINKING_DISPLAY_TEXTS = [_][]const u8{
    "thinking-display-updates",
    "thinking.display",
    "\"display\"",
};
/// The words of a 400 that refuses mid-conversation inline tool changes, in any case.
const INLINE_TOOLS_TEXTS = [_][]const u8{
    "inline-tools",
    "tool_addition",
    "tool_removal",
    "tool_definition",
    "tool_reference",
};
/// The words of a 400 that refuses server-side context editing, in any case.
const CONTEXT_MANAGEMENT_TEXTS = [_][]const u8{
    "context_management",
    "context-management",
    "clear_tool_uses",
    "clear_thinking",
};
/// The words of a 400 that refuses server-side compaction, in any case.
const COMPACTION_TEXTS = [_][]const u8{
    "compact-2026-09-04",
    "\"compaction\"",
    "compaction_block",
};

/// The longest word of a refusal, in bytes: a `Scan` keeps one byte less of the bytes before a
/// chunk, so a word cut between two chunks is found.
const REFUSAL_TEXT_BYTES_MAX = 32;

comptime {
    assert(CACHE_KEY_TEXT.len <= REFUSAL_TEXT_BYTES_MAX);
    for (STRICT_TEXTS) |needle| assert(needle.len <= REFUSAL_TEXT_BYTES_MAX);
    for (FAST_MODE_TEXTS) |needle| assert(needle.len <= REFUSAL_TEXT_BYTES_MAX);
    for (THINKING_DISPLAY_TEXTS) |needle| assert(needle.len <= REFUSAL_TEXT_BYTES_MAX);
    for (INLINE_TOOLS_TEXTS) |needle| assert(needle.len <= REFUSAL_TEXT_BYTES_MAX);
    for (CONTEXT_MANAGEMENT_TEXTS) |needle| assert(needle.len <= REFUSAL_TEXT_BYTES_MAX);
    for (COMPACTION_TEXTS) |needle| assert(needle.len <= REFUSAL_TEXT_BYTES_MAX);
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
    for (FAST_MODE_TEXTS) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) named.insert(.fast_mode);
    }
    for (THINKING_DISPLAY_TEXTS) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) named.insert(.thinking_display);
    }
    for (INLINE_TOOLS_TEXTS) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) named.insert(.inline_tools);
    }
    for (CONTEXT_MANAGEMENT_TEXTS) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) named.insert(.context_management);
    }
    for (COMPACTION_TEXTS) |needle| {
        if (std.ascii.findIgnoreCase(text, needle) != null) named.insert(.compaction);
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
    if (open.contains(.fast_mode)) return .fast_mode;
    if (open.contains(.thinking_display)) return .thinking_display;
    if (open.contains(.inline_tools)) return .inline_tools;
    if (open.contains(.context_management)) return .context_management;
    if (open.contains(.compaction)) return .compaction;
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
        "\"param\":\"prompt_cache_key\",\"other\":\"tools[0].STRICT\"," ++
        "\"more\":\"service_tier thinking.display tool_addition context_management " ++
        "compact-2026-09-04\"}}";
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

// reference: src/agent_core/recover_test.odin:257
test "recover: reference retryable cases and transient curl code enum" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ssl_mac = "curl: (56) LibreSSL SSL_read: LibreSSL/3.3.6: " ++
        "error:1404C3FC:SSL routines:ST_OK:sslv3 alert bad record mac, errno 0";
    try testing.expectEqual(FailClass.transient, try classify(arena, 429, "", .{}));
    try testing.expectEqual(
        FailClass.transient,
        try classify(arena, 0, "no answer (network?)", .{}),
    );
    try testing.expectEqual(
        FailClass.transient,
        try classify(arena, 0, "overloaded_error: Overloaded", .{}),
    );
    try testing.expectEqual(FailClass.transient, try classify(arena, 200, ssl_mac, .{}));
    try testing.expectEqual(FailClass.permanent, try classify(arena, 400, "bad request", .{}));
    try testing.expectEqual(
        FailClass.permanent,
        try classify(arena, 0, "prompt is too long: context exceeds the maximum", .{}),
    );
    try testing.expectEqual(
        FailClass.permanent,
        try classify(arena, 0, "no key for Anthropic", .{}),
    );
    try testing.expectEqual(
        @as(u32, 7000),
        limits_of_text(429, "HTTP/1.1 429 x\r\nretry-after: 7\r\n\r\n", 0).wait_ms,
    );
    try testing.expectEqual(
        @as(u32, 250),
        limits_of_text(429, "HTTP/1.1 429 x\r\nretry-after-ms: 250\r\n\r\n", 0).wait_ms,
    );
    try testing.expectEqual(
        @as(u32, 0),
        limits_of_text(429, "HTTP/1.1 429 x\r\n\r\n", 0).wait_ms,
    );

    const CurlCase = struct { text: []const u8, expected: TransientCurlCode };
    const transient_codes = [_]CurlCase{
        .{ .text = "curl: (6) Could not resolve host", .expected = .could_not_resolve_host },
        .{ .text = "curl: (7) Failed to connect", .expected = .could_not_connect },
        .{ .text = "curl: (16) Error in the HTTP2 framing layer", .expected = .http2 },
        .{ .text = "curl: (18) transfer closed", .expected = .partial_file },
        .{ .text = "curl: (28) Operation timed out", .expected = .operation_timedout },
        .{ .text = "curl: (35) TLS connect error", .expected = .ssl_connect_error },
        .{ .text = "curl: (52) Empty reply from server", .expected = .empty_reply },
        .{ .text = "curl: (55) Send failure", .expected = .send_error },
        .{ .text = "curl: (56) Recv failure", .expected = .recv_error },
        .{ .text = "curl: (92) HTTP/2 stream was not closed cleanly", .expected = .http2_stream },
    };
    for (transient_codes) |case| {
        const lower = try std.ascii.allocLowerString(arena, case.text);
        try testing.expectEqual(case.expected, transient_curl_code(lower).?);
        try testing.expectEqual(FailClass.transient, try classify(arena, 0, case.text, .{}));
        try testing.expectEqual(FailClass.transient, try classify(arena, 200, case.text, .{}));
    }
    const non_transient = [_][]const u8{
        "curl: (1) Received HTTP/0.9 when not allowed",
        "curl: (22) The requested URL returned error",
        "curl: (60) SSL certificate problem",
        "curl: (052) leading zero",
        "curl: (560) out of range",
        "curl: (52 unclosed",
        "curl: () empty",
    };
    for (non_transient) |line| {
        const lower = try std.ascii.allocLowerString(arena, line);
        try testing.expectEqual(@as(?TransientCurlCode, null), transient_curl_code(lower));
        try testing.expectEqual(FailClass.permanent, try classify(arena, 0, line, .{}));
    }
    try testing.expectEqual(
        TransientCurlCode.recv_error,
        transient_curl_code("curl: (1) ignored; curl: (56) recv failure").?,
    );
    try testing.expectEqual(
        TransientCurlCode.empty_reply,
        transient_curl_code("curl: (foo curl: (52) empty reply").?,
    );
}

// reference: src/agent_core/recover_test.odin:547
test "recover: reference transcript classification cases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct {
        status: u16 = 0,
        body: []const u8,
        limits: Limits = .{},
        class: FailClass,
    };
    const cases = [_]Case{
        .{
            .status = 401,
            .body = "{\"error\":{\"message\":\"credential validation failed\"}}",
            .class = .auth,
        },
        .{
            .status = 403,
            .body = "{\"error\":{\"message\":\"credential validation failed\"}}",
            .class = .auth,
        },
        .{
            .status = 401,
            .body = "{\"detail\":\"Provided authentication token is expired. " ++
                "Please try signing in again.\"}",
            .class = .auth,
        },
        .{
            .body = "Claude Code login has expired: open Claude Code to renew it, " ++
                "then retry in ymir",
            .class = .auth,
        },
        .{
            .body = "No Claude subscription access token found; sign in with Claude Code",
            .class = .permanent,
        },
        .{
            .body = "no key for Anthropic: connect it in Settings → Providers",
            .class = .permanent,
        },
        .{ .body = "ymir has no client for provider \"fake\"", .class = .permanent },
        .{
            .body = "no model is set up: add an API key or sign in in Settings → Providers, " ++
                "then pick a model",
            .class = .permanent,
        },
        .{
            .status = 200,
            .body = "curl: (56) LibreSSL SSL_read: error:1404C3FC:SSL routines:ST_OK:" ++
                "sslv3 alert bad record mac, errno 0",
            .class = .transient,
        },
        .{
            .status = 200,
            .body = "OpenAI stream ended before a terminal response",
            .class = .transient,
        },
        .{ .body = "fetch failed", .class = .transient },
        .{
            .status = 529,
            .body = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"," ++
                "\"message\":\"Overloaded\"}}",
            .class = .transient,
        },
        .{
            .status = 429,
            .body = "{\"error\":{\"type\":\"rate_limit_error\"," ++
                "\"message\":\"Number of requests has exceeded your rate limit\"}}",
            .class = .transient,
        },
        .{
            .status = 429,
            .body = "{\"error\":{\"type\":\"rate_limit_error\"}}",
            .limits = .{ .limited = true },
            .class = .quota,
        },
        .{
            .status = 429,
            .body = "slow down",
            .limits = .{ .wait_ms = 3_600_000 },
            .class = .quota,
        },
        .{
            .status = 429,
            .body = "{\"error\":{\"code\":\"insufficient_quota\"," ++
                "\"message\":\"You exceeded your current quota\"}}",
            .class = .quota,
        },
        .{
            .status = 400,
            .body = "{\"error\":{\"message\":\"Your credit balance is too low to " ++
                "access the Anthropic API.\"}}",
            .class = .quota,
        },
        .{ .status = 400, .body = "bad request", .class = .permanent },
        .{
            .status = 400,
            .body = "{\"detail\":\"The 'gpt-6:medium' model is not supported when " ++
                "using Codex with a ChatGPT account.\"}",
            .class = .permanent,
        },
        .{
            .status = 400,
            .body = "This content was flagged for possible cybersecurity risk.",
            .class = .permanent,
        },
        .{
            .status = 400,
            .body = "prompt is too long: 210000 tokens > 200000 maximum",
            .class = .permanent,
        },
    };
    for (cases) |case| {
        const class = try classify(arena, case.status, case.body, case.limits);
        try testing.expectEqual(case.class, class);
    }
}

test "recover: word-bounded request_too_large avoids false positives" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // True payload-size errors match exact/word-bounded markers or HTTP 413.
    const matches = [_]struct { status: u16, body: []const u8 }{
        .{ .status = 413, .body = "Payload error" },
        .{
            .status = 400,
            .body = "{\"type\":\"error\",\"error\":{\"type\":\"request_too_large\"," ++
                "\"message\":\"Request exceeds max\"}}",
        },
        .{ .status = 0, .body = "request_too_large: exceeds maximum size" },
        .{ .status = 400, .body = "Request Entity Too Large" },
        .{ .status = 0, .body = "413 Payload Too Large" },
        .{ .status = 400, .body = "Request too large for model" },
        .{ .status = 400, .body = "Content Too Large" },
    };
    for (matches) |case| {
        try testing.expect(is_request_too_large(case.status, case.body));
        try testing.expectEqual(
            FailClass.permanent,
            try classify(arena, case.status, case.body, .{}),
        );
    }
    // Loose substrings in identifiers or normal user text do NOT match.
    const non_matches = [_][]const u8{
        "my_request_too_large_handler failed",
        "request_too_large2",
        "prerequest_too_large",
        "The compiled Grammar is too large.",
        "normal user text: the file is too large to read",
        "request too largeish value",
        "billing_request_too_large",
    };
    for (non_matches) |body| {
        try testing.expect(!is_request_too_large(400, body));
        try testing.expect(!is_request_too_large(0, body));
    }

    // A transient error mentioning an identifier containing request_too_large stays transient.
    try testing.expectEqual(
        FailClass.transient,
        try classify(arena, 503, "my_request_too_large_handler temporarily unavailable", .{}),
    );
}

test "recover: expanded transient classes cover malformed, upstream SSE, 525, and throttling" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { status: u16, body: []const u8, class: FailClass };
    const cases = [_]Case{
        .{
            .status = 0,
            .body = "MALFORMED_RESPONSE: truncated JSON frame",
            .class = .transient,
        },
        .{
            .status = 200,
            .body = "provider returned malformed response",
            .class = .transient,
        },
        .{
            .status = 200,
            .body = "upstream SSE stream disconnected unexpectedly",
            .class = .transient,
        },
        .{ .status = 0, .body = "upstream_sse error mid-stream", .class = .transient },
        .{ .status = 525, .body = "SSL handshake failed", .class = .transient },
        .{ .status = 0, .body = "HTTP 525: SSL handshake failed", .class = .transient },
        .{
            .status = 200,
            .body = "Too many tokens, please wait before trying again",
            .class = .transient,
        },
        .{ .status = 429, .body = "Too many tokens per minute", .class = .transient },
        .{ .status = 200, .body = "Rate-increase throttling active", .class = .transient },
        .{ .status = 0, .body = "throttled due to rapid rate increase", .class = .transient },
        // Context-full permanent errors stay permanent even if they mention tokens.
        .{
            .status = 400,
            .body = "context length exceeded: too many tokens",
            .class = .permanent,
        },
        .{
            .status = 0,
            .body = "context window maximum exceeded: too many tokens",
            .class = .permanent,
        },
    };
    for (cases) |case| {
        try testing.expectEqual(case.class, try classify(arena, case.status, case.body, .{}));
    }
    try testing.expect(is_transient_text("upstream SSE disconnect"));
    try testing.expect(is_transient_text("SSL handshake failed"));
    try testing.expect(is_transient_text("Too many tokens, please slow down"));
    try testing.expect(is_transient_text("rate-increase limit"));
    try testing.expect(!is_transient_text("request_too_large: body too big"));
    try testing.expect(!is_transient_text("context length exceeded: too many tokens"));
}

test "recover: a 400 that names service_tier or fast mode refuses fast_mode" {
    const none: Features = .empty;
    try testing.expectEqual(
        Feature.fast_mode,
        refused_feature(400, "HTTP 400: Unknown parameter: 'service_tier'.", none).?,
    );
    try testing.expectEqual(
        Feature.fast_mode,
        refused_feature(400, "HTTP 400: Fast mode is not supported for this model.", none).?,
    );
    try testing.expectEqual(
        @as(?Feature, null),
        refused_feature(400, "HTTP 400: Fast mode is not supported.", Features.initOne(.fast_mode)),
    );
}

test "recover: a 400 that names thinking display refuses thinking_display" {
    const none: Features = .empty;
    try testing.expectEqual(
        Feature.thinking_display,
        refused_feature(
            400,
            "HTTP 400: Invalid beta header thinking-display-updates-2026-08-18.",
            none,
        ).?,
    );
    try testing.expectEqual(
        Feature.thinking_display,
        refused_feature(400, "HTTP 400: thinking.display value is not supported.", none).?,
    );
    try testing.expectEqual(
        @as(?Feature, null),
        refused_feature(
            400,
            "HTTP 400: thinking.display unsupported.",
            Features.initOne(.thinking_display),
        ),
    );
}

test "recover: a 400 that names inline tools refuses inline_tools" {
    const none: Features = .empty;
    try testing.expectEqual(
        Feature.inline_tools,
        refused_feature(400, "HTTP 400: Invalid beta inline-tools-2026-09-15.", none).?,
    );
    try testing.expectEqual(
        Feature.inline_tools,
        refused_feature(400, "HTTP 400: Unknown block type tool_addition.", none).?,
    );
    try testing.expectEqual(
        @as(?Feature, null),
        refused_feature(
            400,
            "HTTP 400: tool_addition unsupported.",
            Features.initOne(.inline_tools),
        ),
    );
}

test "recover: a 400 that names context_management or compaction refuses them" {
    const none: Features = .empty;
    try testing.expectEqual(
        Feature.context_management,
        refused_feature(
            400,
            "HTTP 400: Invalid context_management edit clear_tool_uses_20250919.",
            none,
        ).?,
    );
    try testing.expectEqual(
        Feature.compaction,
        refused_feature(400, "HTTP 400: Invalid beta header compact-2026-09-04.", none).?,
    );
    try testing.expectEqual(
        @as(?Feature, null),
        refused_feature(
            400,
            "HTTP 400: context_management unsupported.",
            Features.initOne(.context_management),
        ),
    );
}
