//! The live activity of a running turn on the editor rule: a spinner frame, the time since
//! the turn started, and the tick that draws the next frame. The caller passes the clock.

const std = @import("std");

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
/// The longest label: the frame, the time and the key, with the lines over the editor.
pub const LABEL_BYTES_MAX = 96;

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

/// The label of the busy rule: `⠋ Working 12s · Esc to interrupt`, then the lines over the
/// editor when there are some.
pub fn label(
    buffer: *[LABEL_BYTES_MAX]u8,
    started_ms: i64,
    now_ms: i64,
    overflow: usize,
) []const u8 {
    const ticks = tick(started_ms, now_ms);
    const frame = FRAMES[@intCast(ticks % FRAMES.len)];
    const seconds = @divFloor(ticks * TICK_MS, 1000);
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("{s} Working ", .{frame}) catch unreachable;
    if (seconds < 60) {
        writer.print("{d}s", .{seconds}) catch unreachable;
    } else {
        writer.print("{d}m {d}s", .{ @divFloor(seconds, 60), seconds % 60 }) catch unreachable;
    }
    writer.writeAll(" · Esc to interrupt") catch unreachable;
    if (overflow > 0) writer.print(" · ↑ {d} more", .{overflow}) catch unreachable;
    return writer.buffered();
}

const testing = std.testing;

test "tui spinner: frames, elapsed time, and the next tick from an injected clock" {
    var buffer: [LABEL_BYTES_MAX]u8 = undefined;
    const start: i64 = 5_000;
    const first = "⠋ Working 0s · Esc to interrupt";
    try testing.expectEqualStrings(first, label(&buffer, start, start, 0));
    const second = "⠙ Working 0s · Esc to interrupt";
    try testing.expectEqualStrings(second, label(&buffer, start, start + 150, 0));
    try testing.expectEqualStrings(
        "⠋ Working 1s · Esc to interrupt · ↑ 3 more",
        label(&buffer, start, start + 1_000, 3),
    );
    try testing.expectEqualStrings(
        "⠏ Working 2m 5s · Esc to interrupt",
        label(&buffer, start, start + 125_900, 0),
    );
    // A clock that went back shows the first frame.
    try testing.expectEqualStrings(first, label(&buffer, start, 0, 0));
    try testing.expectEqual(100, wait_ms(start, start));
    try testing.expectEqual(1, wait_ms(start, start + 99));
    try testing.expectEqual(100, wait_ms(start, start + 100));
    try testing.expectEqual(0, tick(start, start + 99));
    try testing.expectEqual(12, tick(start, start + 1_234));
}
