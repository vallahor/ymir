//! The live activity of a running turn on the editor rule: a spinner frame, the time since
//! the turn started, and the tick that draws the next frame. The caller passes the clock.

const std = @import("std");

const Retry = @import("ymir_client").timeline.Retry;
const assert = std.debug.assert;

/// The time between two spinner frames; the loop wakes at most this long after a frame.
pub const TICK_MS = 100;
pub const FRAMES = [_][]const u8{
    "⠋",
    "⠙",
    "⠹",
    "⠸",
    "⠼",
    "⠴",
    "⠦",
    "⠧",
    "⠇",
    "⠏",
};
/// The longest label: the frame, a retry with its two numbers, the time and the key.
pub const LABEL_BYTES_MAX = 112;

/// The ticks since the turn started: the loop draws again when this changes.
pub fn tick(started_ms: i64, now_ms: i64) u64 {
    return @intCast(@divFloor(@max(0, now_ms - started_ms), TICK_MS));
}

/// The time until the next tick.
pub fn wait_ms(started_ms: i64, now_ms: i64) u32 {
    const elapsed = @max(0, now_ms - started_ms);
    const wait: u32 = @intCast(TICK_MS - @mod(elapsed, TICK_MS));
    assert(wait > 0 and wait <= TICK_MS);
    return wait;
}

/// The label of the busy rule: `⠋ Working 12s · Esc to interrupt`, with
/// `Retrying (attempt 2 of 10)` in place of `Working` during a provider retry.
pub fn label(
    buffer: *[LABEL_BYTES_MAX]u8,
    started_ms: i64,
    now_ms: i64,
    retry: ?Retry,
) []const u8 {
    const ticks = tick(started_ms, now_ms);
    const frame = FRAMES[@intCast(ticks % FRAMES.len)];
    const seconds = @divFloor(ticks * TICK_MS, 1000);
    var writer: std.Io.Writer = .fixed(buffer);
    if (retry) |r| {
        writer.print("{s} Retrying (attempt {d} of {d}) ", .{ frame, r.attempt, r.max }) catch
            unreachable;
    } else writer.print("{s} Working ", .{frame}) catch unreachable;
    if (seconds < 60) {
        writer.print("{d}s", .{seconds}) catch unreachable;
    } else {
        writer.print("{d}m {d}s", .{ @divFloor(seconds, 60), seconds % 60 }) catch unreachable;
    }
    writer.writeAll(" · Esc to interrupt") catch unreachable;
    return writer.buffered();
}

const testing = std.testing;

test "tui spinner: frames, elapsed time, and the next tick from an injected clock" {
    var buffer: [LABEL_BYTES_MAX]u8 = undefined;
    const start: i64 = 5_000;
    const first = "⠋ Working 0s · Esc to interrupt";
    try testing.expectEqualStrings(first, label(&buffer, start, start, null));
    const second = "⠙ Working 0s · Esc to interrupt";
    try testing.expectEqualStrings(second, label(&buffer, start, start + 150, null));
    try testing.expectEqualStrings(
        "⠋ Retrying (attempt 2 of 10) 1s · Esc to interrupt",
        label(&buffer, start, start + 1_000, .{ .attempt = 2, .max = 10, .delay_ms = 500 }),
    );
    try testing.expectEqualStrings(
        "⠏ Working 2m 5s · Esc to interrupt",
        label(&buffer, start, start + 125_900, null),
    );
    // A clock that went back shows the first frame.
    try testing.expectEqualStrings(first, label(&buffer, start, 0, null));
    try testing.expectEqual(100, wait_ms(start, start));
    try testing.expectEqual(1, wait_ms(start, start + 99));
    try testing.expectEqual(100, wait_ms(start, start + 100));
    try testing.expectEqual(0, tick(start, start + 99));
    try testing.expectEqual(12, tick(start, start + 1_234));
}
