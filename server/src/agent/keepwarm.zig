//! The keepwarm schedule: when a ping keeps the provider's prompt cache warm.
//!
//! The cache lives `ttl_ms` after its last use. After a request that wrote or read the cache,
//! a ping (the same prefix, one output token) goes at min(90 % of the cache life, the life less
//! 10 s) after the last use, so the next real request reads the cache instead of writing it
//! again. The process loop arms its timer for `due_ms` and calls the agent when it fires:
//! the schedule is a loop timer, not a thread that sleeps.
//!
//! No ping: on a wire without the keepwarm flag (only Anthropic has it), for a small context
//! (the saving is under KEEPWARM_MIN_USD), with the one-hour cache, later than
//! KEEPWARM_LIMIT_MS after the last real request, while an approval waits, after a failed or
//! cold ping, or with `YMIR_KEEPWARM=0`.

const std = @import("std");
const assert = std.debug.assert;

pub const KEEPWARM_PERCENT: i64 = 90;
pub const KEEPWARM_MARGIN_MS: i64 = 10_000;
pub const KEEPWARM_LIMIT_MS: i64 = 60 * 60_000;
pub const CACHE_LIFE_MS: i64 = 5 * 60_000;
/// The least saving of one ping in US$.
pub const KEEPWARM_MIN_USD: f64 = 0.05;
/// The prices per million tokens when the model's are not known: a cache write costs 1.25
/// times the input, a cache read 0.1 times.
pub const CACHE_WRITE_USD: f64 = 6.25;
pub const CACHE_READ_USD: f64 = 0.5;

/// The ping interval of a cache that lives `ttl_ms`.
pub fn every_ms(ttl_ms: i64) i64 {
    assert(ttl_ms > 0);
    return @max(@min(@divTrunc(ttl_ms * KEEPWARM_PERCENT, 100), ttl_ms - KEEPWARM_MARGIN_MS), @divTrunc(ttl_ms, 2));
}

/// A context of `tokens` is worth a ping: the cache write it saves less the read it costs.
pub fn worth(tokens: u64) bool {
    const saving = @as(f64, @floatFromInt(tokens)) * (CACHE_WRITE_USD - CACHE_READ_USD) / 1_000_000;
    return saving >= KEEPWARM_MIN_USD;
}

pub const Keepwarm = struct {
    /// Off: no pings at all (`YMIR_KEEPWARM=0` or a wire without the flag).
    enabled: bool = false,
    ttl_ms: i64 = CACHE_LIFE_MS,
    limit_ms: i64 = KEEPWARM_LIMIT_MS,
    /// A request may be sent again as a ping (null: none fits).
    armed: bool = false,
    /// The last use of the cache (wall ms).
    touched_ms: i64 = 0,
    /// The last real request (wall ms).
    real_ms: i64 = 0,
    pings: u32 = 0,
    errors: u32 = 0,

    /// After a real request: its usage decides whether pings may follow.
    pub fn remember(keepwarm: *Keepwarm, now_ms: i64, cached_tokens: u64, context_tokens: u64, long_cache: bool) void {
        keepwarm.real_ms = now_ms;
        keepwarm.touched_ms = now_ms;
        keepwarm.armed = keepwarm.enabled and cached_tokens > 0 and !long_cache and worth(context_tokens);
    }

    /// When the next ping is due (wall ms); null: none.
    pub fn due_ms(keepwarm: *const Keepwarm, approval_waiting: bool) ?i64 {
        if (!keepwarm.armed or approval_waiting) return null;
        const at = keepwarm.touched_ms + every_ms(keepwarm.ttl_ms);
        if (at > keepwarm.real_ms + keepwarm.limit_ms) return null;
        return at;
    }

    /// The timer fired at `now_ms`: true when a ping goes now.
    pub fn fire(keepwarm: *const Keepwarm, now_ms: i64, approval_waiting: bool) bool {
        const at = keepwarm.due_ms(approval_waiting) orelse return false;
        return now_ms >= at;
    }

    /// After a ping: a warm answer moves the last use; a failed or cold one ends the pings.
    pub fn pinged(keepwarm: *Keepwarm, now_ms: i64, ok: bool, cache_read: u64) void {
        if (!ok) {
            keepwarm.errors += 1;
            keepwarm.armed = false;
            return;
        }
        keepwarm.pings += 1;
        keepwarm.touched_ms = now_ms;
        // A cold cache: this ping wrote it again; more pings would not save the round.
        if (cache_read == 0) keepwarm.armed = false;
    }
};

const testing = std.testing;

test "agent keepwarm: the interval, the worth and the stop rules" {
    try testing.expectEqual(@as(i64, 270_000), every_ms(CACHE_LIFE_MS));
    try testing.expectEqual(@as(i64, 10_000), every_ms(20_000));
    try testing.expect(!worth(8_000));
    try testing.expect(worth(10_000));

    var keepwarm: Keepwarm = .{ .enabled = true };
    keepwarm.remember(1_000, 50_000, 50_000, false);
    try testing.expectEqual(@as(?i64, 271_000), keepwarm.due_ms(false));
    try testing.expect(!keepwarm.fire(270_999, false));
    try testing.expect(keepwarm.fire(271_000, false));
    // An approval waits: no ping.
    try testing.expect(keepwarm.due_ms(true) == null);
    try testing.expect(!keepwarm.fire(271_000, true));
    keepwarm.pinged(271_000, true, 50_000);
    try testing.expectEqual(@as(?i64, 541_000), keepwarm.due_ms(false));
    // A cold ping ends the pings.
    keepwarm.pinged(541_000, true, 0);
    try testing.expect(keepwarm.due_ms(false) == null);
    // Past the limit after the last real request.
    keepwarm.remember(0, 50_000, 50_000, false);
    keepwarm.limit_ms = 200_000;
    try testing.expect(keepwarm.due_ms(false) == null);
    // Small contexts, the hour cache, no cache use and a disabled schedule: none.
    var small: Keepwarm = .{ .enabled = true };
    small.remember(0, 100, 100, false);
    try testing.expect(small.due_ms(false) == null);
    small.remember(0, 50_000, 50_000, true);
    try testing.expect(small.due_ms(false) == null);
    small.remember(0, 0, 50_000, false);
    try testing.expect(small.due_ms(false) == null);
    var off: Keepwarm = .{};
    off.remember(0, 50_000, 50_000, false);
    try testing.expect(off.due_ms(false) == null);
}
