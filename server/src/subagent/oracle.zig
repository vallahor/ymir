//! The oracle cycle of a main session: while main is busy, a subagent's call to main can wait
//! too long. Then main asks for an oracle, a session that answers the waiting calls from
//! main's context. This file holds the pure decisions; the runner reads the rows, asks
//! `check` and acts on the answer.

const std = @import("std");
const assert = std.debug.assert;

/// A call to main waits this long while main is busy before main asks for an oracle.
pub const ORACLE_AFTER_MS: i64 = 30_000;
/// After one ask, main asks again no sooner than this while the calls stay unanswered.
pub const ORACLE_AGAIN_MS: i64 = 60_000;

/// The state of main's continuation. Only a ready continuation owns the next turn; a paused
/// one waits for the user and leaves main free for mail.
pub const Continuation = enum { disabled, waiting, paused, ready };

/// Main is busy while a turn runs or a ready continuation owns the next turn.
pub fn busy(running: bool, continuation: Continuation) bool {
    return running or continuation == .ready;
}

/// What main remembers of its cycle between checks.
pub const Cycle = struct {
    /// Wall ms of the last ask that no end followed; 0: none.
    asked_ms: i64 = 0,
    /// The count of asks of this session: each ask starts a new cycle.
    generation: u32 = 0,
};

/// What the rows and the turn say now.
pub const Input = struct {
    busy: bool,
    /// Main asks the user now: a waiting call is due at once.
    asking: bool = false,
    /// Unanswered calls to main that no handler took.
    waiting: u32 = 0,
    /// Wall ms of the oldest of `waiting`; ignored when `waiting` is 0.
    oldest_at_ms: i64 = 0,
    /// An oracle handles main's calls now (its handler row exists).
    oracle_open: bool = false,
    /// Unanswered calls routed to the open oracle.
    routed_open: u32 = 0,
};

pub const Decision = enum {
    /// Nothing to do.
    none,
    /// Publish `x-ymir/oracle {end: false}`: a new cycle.
    ask,
    /// Publish `x-ymir/oracle {end: true}`, route the unanswered calls back to main and end
    /// the oracle.
    end,
};

pub fn check(cycle: Cycle, input: Input, now_ms: i64) Decision {
    if (input.oracle_open) {
        // One oracle per main: it ends when main is free again or nothing is left for it.
        if (!input.busy) return .end;
        if (input.routed_open == 0 and input.waiting == 0) return .end;
        return .none;
    }
    if (cycle.asked_ms != 0) {
        // Asked, no oracle yet: main idle again ends the cycle; else wait before a new ask.
        if (!input.busy) return .end;
        if (now_ms - cycle.asked_ms < ORACLE_AGAIN_MS) return .none;
    }
    if (!input.busy) return .none;
    if (input.waiting == 0) return .none;
    if (input.asking) return .ask;
    if (now_ms - input.oldest_at_ms >= ORACLE_AFTER_MS) return .ask;
    return .none;
}

/// The cycle after `decision` went out at `now_ms`.
pub fn apply(cycle: Cycle, decision: Decision, now_ms: i64) Cycle {
    assert(now_ms > 0);
    return switch (decision) {
        .none => cycle,
        .ask => .{ .asked_ms = now_ms, .generation = cycle.generation + 1 },
        .end => .{ .asked_ms = 0, .generation = cycle.generation },
    };
}

const testing = std.testing;
const FakeClock = @import("../clock.zig").FakeClock;

const T0: i64 = 1767323100000;

test "oracle: main is busy while a turn runs or a continuation is ready; a paused one is not busy" {
    try testing.expect(busy(true, .disabled));
    try testing.expect(busy(false, .ready));
    try testing.expect(!busy(false, .paused));
    try testing.expect(!busy(false, .waiting));
    try testing.expect(!busy(false, .disabled));
    try testing.expect(busy(true, .paused));
}

test "oracle: an idle or paused main asks for no oracle, however old the call" {
    var fake: FakeClock = .{ .wall = T0 };
    const clock = fake.clock();
    fake.advance_ns(10 * ORACLE_AFTER_MS * std.time.ns_per_ms);
    const idle: Input = .{ .busy = busy(false, .disabled), .waiting = 1, .oldest_at_ms = T0 };
    try testing.expectEqual(Decision.none, check(.{}, idle, clock.wall_ms()));
    const paused: Input = .{ .busy = busy(false, .paused), .waiting = 1, .oldest_at_ms = T0 };
    try testing.expectEqual(Decision.none, check(.{}, paused, clock.wall_ms()));
}

test "oracle: a busy main asks once a call waited 30 s, at once when it asks the user" {
    var fake: FakeClock = .{ .wall = T0 };
    const clock = fake.clock();
    const input: Input = .{ .busy = true, .waiting = 1, .oldest_at_ms = T0 };
    try testing.expectEqual(Decision.none, check(.{}, .{ .busy = true }, clock.wall_ms()));
    fake.advance_ns((ORACLE_AFTER_MS - 1) * std.time.ns_per_ms);
    try testing.expectEqual(Decision.none, check(.{}, input, clock.wall_ms()));
    var asking = input;
    asking.asking = true;
    try testing.expectEqual(Decision.ask, check(.{}, asking, clock.wall_ms()));
    fake.advance_ns(std.time.ns_per_ms);
    try testing.expectEqual(Decision.ask, check(.{}, input, clock.wall_ms()));
    const cycle = apply(.{}, .ask, clock.wall_ms());
    try testing.expectEqual(@as(u32, 1), cycle.generation);
    try testing.expectEqual(clock.wall_ms(), cycle.asked_ms);
}

test "oracle: no new ask before 60 s; the next ask counts the next generation" {
    var fake: FakeClock = .{ .wall = T0 + ORACLE_AFTER_MS };
    const clock = fake.clock();
    const input: Input = .{ .busy = true, .waiting = 2, .oldest_at_ms = T0, .asking = true };
    var cycle = apply(.{}, check(.{}, input, clock.wall_ms()), clock.wall_ms());
    try testing.expectEqual(@as(u32, 1), cycle.generation);
    fake.advance_ns((ORACLE_AGAIN_MS - 1) * std.time.ns_per_ms);
    try testing.expectEqual(Decision.none, check(cycle, input, clock.wall_ms()));
    fake.advance_ns(std.time.ns_per_ms);
    const again = check(cycle, input, clock.wall_ms());
    try testing.expectEqual(Decision.ask, again);
    cycle = apply(cycle, again, clock.wall_ms());
    try testing.expectEqual(@as(u32, 2), cycle.generation);
}

test "oracle: one oracle at a time; it ends when main is idle or every routed call is answered" {
    var fake: FakeClock = .{ .wall = T0 };
    const clock = fake.clock();
    const cycle = apply(.{}, .ask, clock.wall_ms());
    fake.advance_ns(10 * ORACLE_AGAIN_MS * std.time.ns_per_ms);
    // An open oracle: no second ask, however long new calls wait.
    const open: Input = .{
        .busy = true,
        .waiting = 3,
        .oldest_at_ms = T0,
        .oracle_open = true,
        .routed_open = 1,
    };
    try testing.expectEqual(Decision.none, check(cycle, open, clock.wall_ms()));
    var answered = open;
    answered.waiting = 0;
    answered.routed_open = 0;
    try testing.expectEqual(Decision.end, check(cycle, answered, clock.wall_ms()));
    var idle = open;
    idle.busy = false;
    try testing.expectEqual(Decision.end, check(cycle, idle, clock.wall_ms()));
    const ended = apply(cycle, .end, clock.wall_ms());
    try testing.expectEqual(@as(i64, 0), ended.asked_ms);
    try testing.expectEqual(@as(u32, 1), ended.generation);
}

test "oracle: an ask with no oracle yet ends when main goes idle" {
    const cycle = apply(.{}, .ask, T0);
    try testing.expectEqual(Decision.end, check(cycle, .{ .busy = false }, T0 + 1));
    try testing.expectEqual(Decision.none, check(.{}, .{ .busy = false }, T0 + 1));
}
