//! The window gate delays work without changing its cause or consuming its deadline.
const std = @import("std");
const Schedule = @import("ymui").renderer.Schedule;

pub const Visibility = enum { focused, background, hidden };
const BACKGROUND_INTERVAL_MS = 33;

/// Null means wait for an event. Zero means draw now. A new focus or show event
/// causes the caller to check again, even if the previous wait had no deadline.
pub fn delay(
    visibility: Visibility,
    last_present_ms: ?u64,
    now_ms: u64,
    schedule: Schedule,
    pending: bool,
) ?u32 {
    if (visibility == .hidden) return null;
    const work: u32 = if (pending or schedule.input) 0 else schedule.timeout_ms(now_ms) orelse
        return null;
    if (visibility == .focused) return work;
    const last = last_present_ms orelse return work;
    const remaining = (last +| BACKGROUND_INTERVAL_MS) -| now_ms;
    return @max(work, @as(u32, @intCast(@min(remaining, std.math.maxInt(u32)))));
}

test "window pacing: a dirty background window waits but a focused window draws now" {
    const expect = std.testing.expectEqual;
    const input: Schedule = .{ .input = true };
    try expect(@as(?u32, 0), delay(.background, null, 50, input, false));
    try expect(@as(?u32, 33), delay(.background, 50, 50, input, false));
    try expect(@as(?u32, 1), delay(.background, 50, 82, .{}, true));
    try expect(@as(?u32, 0), delay(.background, 50, 83, input, false));
    try expect(@as(?u32, 0), delay(.focused, 50, 51, input, false));
    try expect(@as(?u32, null), delay(.background, 50, 51, .{}, false));
}

test "window pacing: hidden suppresses input, work and animation until restored" {
    const expect = std.testing.expectEqual;
    const timer: Schedule = .{ .wake_at_ms = 120 };
    try expect(@as(?u32, null), delay(.hidden, 0, 200, .{ .input = true }, false));
    try expect(@as(?u32, null), delay(.hidden, 0, 200, timer, true));
    try expect(@as(?u32, null), delay(.hidden, 0, 200, timer, false));
    try expect(@as(?u32, 0), delay(.focused, 0, 200, timer, false));
    try expect(@as(?u32, 0), delay(.background, 0, 200, timer, false));
    try expect(@as(?u32, 70), delay(.background, 40, 50, timer, false));
    try expect(@as(?u32, 23), delay(.background, 40, 50, .{ .wake_at_ms = 54 }, false));
}
