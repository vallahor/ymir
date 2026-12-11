//! The window gate delays work without changing its cause or consuming its deadline.
const std = @import("std");
const ymui = @import("ymui");
const Schedule = ymui.renderer.Schedule;
const frame_stats = @import("frame_stats.zig");

pub const Visibility = enum { focused, background, hidden };
const BACKGROUND_INTERVAL_MS = 33;
/// The least time between two frames that only host messages cause, while focused: one refresh
/// of a 60 Hz display. A model streams faster than that; the frames between two refreshes are
/// never seen, so one burst of deltas lands in one frame.
const HOST_INTERVAL_MS = ymui.renderer.FRAME_INTERVAL_MS;

/// The work that waits to be drawn beside the schedule.
pub const Pending = enum {
    none,
    /// Host messages changed the app: a stream of deltas.
    host,
    /// Input, an intent, an expose or a forced frame: drawn at once.
    now,

    pub fn of(reason: ?frame_stats.Reason) Pending {
        const known = reason orelse return .none;
        return switch (known) {
            .host => .host,
            .initial, .input, .intent, .deadline, .forced => .now,
        };
    }
};

/// Null means wait for an event. Zero means draw now. A new focus or show event
/// causes the caller to check again, even if the previous wait had no deadline.
pub fn delay(
    visibility: Visibility,
    last_present_ms: ?u64,
    now_ms: u64,
    schedule: Schedule,
    pending: Pending,
) ?u32 {
    if (visibility == .hidden) return null;
    const timer = schedule.timeout_ms(now_ms);
    const work: u32 = if (schedule.input) 0 else switch (pending) {
        .now => 0,
        // A stream of deltas draws once per display refresh, or earlier when a timer is due.
        .host => @min(
            timer orelse HOST_INTERVAL_MS,
            since_present(last_present_ms, now_ms, HOST_INTERVAL_MS),
        ),
        .none => timer orelse return null,
    };
    if (visibility == .focused) return work;
    return @max(work, since_present(last_present_ms, now_ms, BACKGROUND_INTERVAL_MS));
}

/// The milliseconds until `interval_ms` has passed since the last present; 0 before the first.
fn since_present(last_present_ms: ?u64, now_ms: u64, interval_ms: u64) u32 {
    const last = last_present_ms orelse return 0;
    const remaining = (last +| interval_ms) -| now_ms;
    return @intCast(@min(remaining, std.math.maxInt(u32)));
}

test "window pacing: a dirty background window waits but a focused window draws now" {
    const expect = std.testing.expectEqual;
    const input: Schedule = .{ .input = true };
    try expect(@as(?u32, 0), delay(.background, null, 50, input, .none));
    try expect(@as(?u32, 33), delay(.background, 50, 50, input, .none));
    try expect(@as(?u32, 1), delay(.background, 50, 82, .{}, .now));
    try expect(@as(?u32, 0), delay(.background, 50, 83, input, .none));
    try expect(@as(?u32, 0), delay(.focused, 50, 51, input, .none));
    try expect(@as(?u32, null), delay(.background, 50, 51, .{}, .none));
}

test "window pacing: focused host work waits one frame interval after the last present" {
    const expect = std.testing.expectEqual;
    try expect(@as(?u32, 11), delay(.focused, 100, 105, .{}, .host));
    try expect(@as(?u32, 0), delay(.focused, 100, 116, .{}, .host));
    try expect(@as(?u32, 0), delay(.focused, null, 105, .{}, .host));
    try expect(@as(?u32, 3), delay(.focused, 100, 105, .{ .wake_at_ms = 108 }, .host));
    // A key press during a stream draws at once.
    try expect(@as(?u32, 0), delay(.focused, 100, 105, .{ .input = true }, .host));
    try expect(@as(?u32, 0), delay(.focused, 100, 105, .{}, .now));
    try expect(@as(?u32, 33), delay(.background, 100, 100, .{}, .host));
}

test "window pacing: hidden suppresses input, work and animation until restored" {
    const expect = std.testing.expectEqual;
    const timer: Schedule = .{ .wake_at_ms = 120 };
    try expect(@as(?u32, null), delay(.hidden, 0, 200, .{ .input = true }, .none));
    try expect(@as(?u32, null), delay(.hidden, 0, 200, timer, .now));
    try expect(@as(?u32, null), delay(.hidden, 0, 200, timer, .none));
    try expect(@as(?u32, 0), delay(.focused, 0, 200, timer, .none));
    try expect(@as(?u32, 0), delay(.background, 0, 200, timer, .none));
    try expect(@as(?u32, 70), delay(.background, 40, 50, timer, .none));
    try expect(@as(?u32, 23), delay(.background, 40, 50, .{ .wake_at_ms = 54 }, .none));
}
