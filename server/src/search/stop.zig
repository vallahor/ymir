//! When a file search must end: the tool call's stop flag (a cancel or an interrupt) and its
//! deadline. Every search backend checks it between bounded steps (a page of results, a file, a
//! wait slice), so a search ends at most one step after the stop.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

pub const Stop = struct {
    io: Io,
    /// Set by another thread to end the search; null: no cancel.
    flag: ?*const std.atomic.Value(bool) = null,
    /// On the awake clock; null: no deadline.
    deadline: ?Io.Clock.Timestamp = null,

    pub const Error = error{ Canceled, Timeout };

    /// A stop with a deadline `ms` from now.
    pub fn after_ms(io: Io, flag: ?*const std.atomic.Value(bool), ms: u64) Stop {
        const capped: i64 = @intCast(@min(ms, std.math.maxInt(u32)));
        return .{ .io = io, .flag = flag, .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(capped), .clock = .awake }) };
    }

    /// error.Canceled when the flag is set, error.Timeout when the deadline passed.
    pub fn check(stop: Stop) Error!void {
        if (stop.flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (stop.deadline) |deadline| {
            assert(deadline.clock == .awake);
            if (deadline.durationFromNow(stop.io).raw.nanoseconds <= 0) return error.Timeout;
        }
    }

    /// The milliseconds left before the deadline, at most `cap_ms` and at least 1 (a step
    /// with no time left is refused by `check` first).
    pub fn left_ms(stop: Stop, cap_ms: u64) u64 {
        assert(cap_ms > 0);
        const deadline = stop.deadline orelse return cap_ms;
        const left = deadline.durationFromNow(stop.io).raw.toMilliseconds();
        if (left <= 0) return 1;
        return @min(cap_ms, @as(u64, @intCast(left)));
    }
};

const testing = std.testing;

test "search stop: a set flag cancels, a passed deadline times out, the time left is capped" {
    var flag: std.atomic.Value(bool) = .init(false);
    const open: Stop = .{ .io = testing.io, .flag = &flag };
    try open.check();
    try testing.expectEqual(50, open.left_ms(50));
    flag.store(true, .release);
    try testing.expectError(error.Canceled, open.check());
    const passed: Stop = .{ .io = testing.io, .deadline = .fromNow(testing.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }) };
    try testing.expectError(error.Timeout, passed.check());
    try testing.expectEqual(1, passed.left_ms(50));
    const later = Stop.after_ms(testing.io, null, 60_000);
    try later.check();
    try testing.expectEqual(100, later.left_ms(100));
}
