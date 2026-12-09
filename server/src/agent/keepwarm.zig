//! The keepwarm schedule: when a ping keeps the provider's prompt cache warm while a tool round
//! runs.
//!
//! The cache lives `ttl_ms` after its last use. After each answered request that wrote or read
//! the cache, the agent keeps the request. While a tool round runs, a timer sends it again with
//! one output token at min(90 % of the cache life, the life less 10 s) after the last use, so
//! the next real request reads the cache instead of writing it again. At the round's end the
//! round's pings go to the run's stats and the session's usage. At the turn's end the kept
//! request goes: there are no pings between turns.
//!
//! No ping: on a wire without the keepwarm flag (only Anthropic has it), for a small context
//! (the saving is under KEEPWARM_MIN_USD), with the one-hour cache, later than
//! KEEPWARM_LIMIT_MS after the last real request, for a cache that is already cold, in a round
//! that waits or asks the user, while an approval waits, after a failed or cold ping, in a
//! 429's quiet time, or with `YMIR_KEEPWARM=0`.

const Keepwarm = @This();

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");

/// Off: no pings at all (`YMIR_KEEPWARM=0` or a wire without the flag).
enabled: bool = false,
ttl_ms: i64 = CACHE_LIFE_MS,
prices: Prices = .{},
limit_ms: i64 = KEEPWARM_LIMIT_MS,
/// A request is kept and may be sent again as a ping.
kept: bool = false,
/// The last use of the cache (wall ms).
touched_ms: i64 = 0,
/// The last real request (wall ms).
real_ms: i64 = 0,
/// A 429 answered a ping: no round starts before this (wall ms).
quiet_until_ms: i64 = 0,
/// The pings of the running round. Only the round's timer writes it while the round runs.
round: Round = .{},

/// What the pings of one round got.
pub const Round = struct {
    pings: u32 = 0,
    errors: u32 = 0,
    /// The tokens of all pings.
    usage: types.Usage = .{},
    /// The cost the provider reported for its pings, in US$. A ping with none adds nothing: the
    /// cost holds no estimate (src/agent_core/keepwarm.odin:267).
    cost_reported: f64 = 0,
};

pub const KEEPWARM_PERCENT: i64 = 90;
pub const KEEPWARM_MARGIN_MS: i64 = 10_000;
pub const KEEPWARM_LIMIT_MS: i64 = 60 * 60_000;
/// A 429 without a retry-after: no pings for this long.
pub const KEEPWARM_429_MS: i64 = 60_000;
/// How often the waiting timer looks at the round's end.
pub const KEEPWARM_SLICE_MS: i64 = 50;
pub const CACHE_LIFE_MS: i64 = 5 * 60_000;
/// The least saving of one ping in US$.
pub const KEEPWARM_MIN_USD: f64 = 0.05;
/// The prices per million tokens when the model's are not known: a cache write costs 1.25
/// times the input, a cache read 0.1 times.
pub const CACHE_WRITE_USD: f64 = 6.25;
pub const CACHE_READ_USD: f64 = 0.5;

pub const Prices = struct {
    write: f64 = CACHE_WRITE_USD,
    read: f64 = CACHE_READ_USD,
};

/// The ping interval of a cache that lives `ttl_ms`.
pub fn every_ms(ttl_ms: i64) i64 {
    assert(ttl_ms > 0);
    return @max(
        @min(@divTrunc(ttl_ms * KEEPWARM_PERCENT, 100), ttl_ms - KEEPWARM_MARGIN_MS),
        @divTrunc(ttl_ms, 2),
    );
}

/// A context of `tokens` is worth a ping: the cache write it saves less the read it costs.
pub fn worth(tokens: u64, prices: Prices) bool {
    const rates: Prices = if (prices.write > prices.read) prices else .{};
    const saving = @as(f64, @floatFromInt(tokens)) * (rates.write - rates.read) / 1_000_000;
    return saving >= KEEPWARM_MIN_USD;
}

/// After an answered request: its usage decides whether its request is kept for pings.
/// `touched_ms`: the cache's last use.
pub fn remember(
    keepwarm: *Keepwarm,
    now_ms: i64,
    touched_ms: i64,
    usage: types.Usage,
    long_cache: bool,
) void {
    keepwarm.real_ms = now_ms;
    keepwarm.touched_ms = touched_ms;
    const context = usage.input + usage.cache_read + usage.cache_write;
    keepwarm.kept = keepwarm.enabled and usage.cache_read + usage.cache_write > 0 and
        !long_cache and worth(context, keepwarm.prices);
}

/// The kept request goes: a new request or the turn's end.
pub fn forget(keepwarm: *Keepwarm) void {
    keepwarm.kept = false;
}

/// A ping at `at_ms` comes later than the limit after the last real request.
fn past_limit(keepwarm: *const Keepwarm, at_ms: i64) bool {
    return at_ms > keepwarm.real_ms + keepwarm.limit_ms;
}

/// A tool round may start its timer at `now_ms`.
pub fn may_start(keepwarm: *const Keepwarm, now_ms: i64) bool {
    if (!keepwarm.kept or keepwarm.ttl_ms <= 0) return false;
    if (now_ms < keepwarm.quiet_until_ms or keepwarm.past_limit(now_ms)) return false;
    // Already cold: nothing to keep warm.
    return now_ms - keepwarm.touched_ms <= keepwarm.ttl_ms;
}

/// When the round's next ping is due (wall ms); null: none, it would be past the limit.
pub fn next_ms(keepwarm: *const Keepwarm) ?i64 {
    assert(keepwarm.kept);
    const at = keepwarm.touched_ms + every_ms(keepwarm.ttl_ms);
    if (keepwarm.past_limit(at)) return null;
    return at;
}

/// After a ping: true when the round's pings go on. A ping without usage failed; a warm one
/// moves the last use; a cold one (no cache read) wrote the cache again, so more pings would
/// not save the round.
pub fn pinged(keepwarm: *Keepwarm, now_ms: i64, usage: ?types.Usage) bool {
    const got = usage orelse {
        keepwarm.round.errors += 1;
        return false;
    };
    const round = &keepwarm.round;
    round.pings += 1;
    add(&round.usage, got);
    if (got.cost) |cost| round.cost_reported += cost;
    keepwarm.touched_ms = now_ms;
    return got.cache_read > 0;
}

/// A 429 refused a ping: no round starts until its retry-after (0: KEEPWARM_429_MS).
pub fn quiet(keepwarm: *Keepwarm, now_ms: i64, wait_ms: u32) void {
    keepwarm.quiet_until_ms = now_ms + if (wait_ms > 0) @as(i64, wait_ms) else KEEPWARM_429_MS;
}

/// Read-only keepwarm state snapshot for wait progress indicators and notices.
pub const Snapshot = struct {
    active: bool = false,
    pings: u32 = 0,
    errors: u32 = 0,
    next_ping_ms: ?i64 = null,
};

/// Number of keepwarm pings completed in the current round.
pub fn ping_count(keepwarm: *const Keepwarm) u32 {
    return keepwarm.round.pings;
}

/// True when keepwarm is enabled and eligible to ping at `now_ms`.
pub fn is_active(keepwarm: *const Keepwarm, now_ms: i64) bool {
    return keepwarm.enabled and keepwarm.may_start(now_ms);
}

/// Read-only snapshot of the current keepwarm round at `now_ms`.
pub fn snapshot(keepwarm: *const Keepwarm, now_ms: i64) Snapshot {
    const active = keepwarm.is_active(now_ms);
    return .{
        .active = active,
        .pings = keepwarm.round.pings,
        .errors = keepwarm.round.errors,
        .next_ping_ms = if (active) keepwarm.next_ms() else null,
    };
}

fn add(sum: *types.Usage, usage: types.Usage) void {
    sum.input += usage.input;
    sum.output += usage.output;
    sum.cache_read += usage.cache_read;
    sum.cache_write += usage.cache_write;
    sum.cache_write_1h += usage.cache_write_1h;
}

const testing = std.testing;

// reference: src/agent_core/keepwarm_test.odin:198 (the interval and the saving floor), :214
test "agent keepwarm: the interval, the worth and the stop rules" {
    try testing.expectEqual(@as(i64, 270_000), every_ms(CACHE_LIFE_MS));
    try testing.expectEqual(@as(i64, 10_000), every_ms(20_000));
    try testing.expect(!worth(8_000, .{}));
    try testing.expect(worth(10_000, .{}));
    try testing.expect(!worth(49_999, .{ .write = 2, .read = 1 }));
    try testing.expect(worth(50_000, .{ .write = 2, .read = 1 }));
    try testing.expect(worth(10_000, .{ .write = 1, .read = 1 }));
    try testing.expect(worth(10_000, .{ .write = 0, .read = 1 }));

    const warm: types.Usage = .{ .input = 10, .cache_read = 50_000 };
    var keepwarm: Keepwarm = .{ .enabled = true };
    keepwarm.remember(1_000, 1_000, warm, false);
    try testing.expect(keepwarm.may_start(1_000));
    try testing.expectEqual(@as(?i64, 271_000), keepwarm.next_ms());
    // A warm ping moves the last use and goes on; its tokens count for the round.
    try testing.expect(keepwarm.pinged(271_000, warm));
    try testing.expectEqual(@as(?i64, 541_000), keepwarm.next_ms());
    try testing.expectEqual(@as(u32, 1), keepwarm.round.pings);
    try testing.expectEqual(@as(u64, 50_000), keepwarm.round.usage.cache_read);
    try testing.expectEqual(@as(f64, 0), keepwarm.round.cost_reported);
    // A reported cost is kept as it is.
    try testing.expect(keepwarm.pinged(541_000, .{ .cache_read = 5, .cost = 0.25 }));
    try testing.expectEqual(@as(f64, 0.25), keepwarm.round.cost_reported);
    // A cold ping and a failed one end the round's pings; a failure counts as an error.
    try testing.expect(!keepwarm.pinged(811_000, .{ .cache_write = 50_000 }));
    try testing.expect(!keepwarm.pinged(811_000, null));
    try testing.expectEqual(@as(u32, 1), keepwarm.round.errors);
    // A cache older than its life is cold: no round starts.
    keepwarm.remember(0, 0, warm, false);
    try testing.expect(!keepwarm.may_start(CACHE_LIFE_MS + 1));
    // A 429's quiet time: its retry-after, else a minute.
    keepwarm.quiet(10, 0);
    try testing.expect(!keepwarm.may_start(10 + KEEPWARM_429_MS - 1));
    try testing.expect(keepwarm.may_start(10 + KEEPWARM_429_MS));
    keepwarm.quiet(10, 5);
    try testing.expect(keepwarm.may_start(15));
    // Past the limit after the last real request.
    keepwarm.limit_ms = 200_000;
    try testing.expect(keepwarm.next_ms() == null);
    // Small contexts, the hour cache, no cache use, a disabled schedule and a forgotten
    // request: none.
    var small: Keepwarm = .{ .enabled = true, .prices = .{ .write = 2, .read = 1 } };
    small.remember(0, 0, .{ .cache_write = 49_999 }, false);
    try testing.expect(!small.may_start(0));
    small.remember(0, 0, .{ .cache_read = 100 }, false);
    try testing.expect(!small.may_start(0));
    small.remember(0, 0, warm, true);
    try testing.expect(!small.may_start(0));
    small.remember(0, 0, .{ .input = 50_000 }, false);
    try testing.expect(!small.may_start(0));
    small.remember(0, 0, .{ .cache_write = 50_000 }, false);
    try testing.expect(small.may_start(0));
    small.forget();
    try testing.expect(!small.may_start(0));
    var off: Keepwarm = .{};
    off.remember(0, 0, warm, false);
    try testing.expect(!off.may_start(0));
}

test "agent keepwarm: ping_count, is_active, and snapshot reflect current round state" {
    const warm: types.Usage = .{ .input = 10, .cache_read = 50_000 };
    var kw: Keepwarm = .{ .enabled = true };
    try testing.expect(!kw.is_active(1_000));
    try testing.expectEqual(@as(u32, 0), kw.ping_count());
    try testing.expectEqual(Snapshot{}, kw.snapshot(1_000));

    kw.remember(1_000, 1_000, warm, false);
    try testing.expect(kw.is_active(1_000));
    const before = kw.snapshot(1_000);
    try testing.expect(before.active);
    try testing.expectEqual(@as(u32, 0), before.pings);
    try testing.expectEqual(@as(u32, 0), before.errors);
    try testing.expectEqual(@as(?i64, 271_000), before.next_ping_ms);

    try testing.expect(kw.pinged(271_000, warm));
    try testing.expectEqual(@as(u32, 1), kw.ping_count());
    const after = kw.snapshot(271_000);
    try testing.expect(after.active);
    try testing.expectEqual(@as(u32, 1), after.pings);
    try testing.expectEqual(@as(?i64, 541_000), after.next_ping_ms);

    kw.forget();
    try testing.expect(!kw.is_active(271_000));
    const gone = kw.snapshot(271_000);
    try testing.expect(!gone.active);
    try testing.expectEqual(@as(?i64, null), gone.next_ping_ms);
    try testing.expectEqual(@as(u32, 1), gone.pings);
}
