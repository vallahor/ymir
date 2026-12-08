//! Short texts for usage numbers, shared by the GUI and the TUI: dollars and token counts.

const std = @import("std");

/// The bytes of the longest text of this file.
pub const TEXT_MAX = 32;

/// "$1.25". Values under a cent and over zero are "<$0.01".
pub fn money(buffer: *[TEXT_MAX]u8, usd: f64) []const u8 {
    if (!std.math.isFinite(usd)) return "$?";
    if (usd > 0 and usd < 0.005) return "<$0.01";
    return std.mem.print(buffer, "${d:.2}", .{usd}) catch "$?";
}

/// "999", "12.5K", "450K", "1.2M", "3.4B".
pub fn tokens(buffer: *[TEXT_MAX]u8, count: u64) []const u8 {
    const value: f64 = @floatFromInt(count);
    if (count < 1_000) return std.mem.print(buffer, "{d}", .{count}) catch unreachable;
    if (count < 100_000) return std.mem.print(buffer, "{d:.1}K", .{value / 1e3}) catch unreachable;
    if (count < 1_000_000) {
        return std.mem.print(buffer, "{d:.0}K", .{value / 1e3}) catch unreachable;
    }
    if (count < 1_000_000_000) {
        return std.mem.print(buffer, "{d:.1}M", .{value / 1e6}) catch unreachable;
    }
    return std.mem.print(buffer, "{d:.1}B", .{value / 1e9}) catch unreachable;
}

/// "40%" of a fraction from 0 to 1; outside values are clamped.
pub fn percent(buffer: *[TEXT_MAX]u8, fraction: f64) []const u8 {
    const clamped = if (std.math.isFinite(fraction)) std.math.clamp(fraction, 0, 1) else 0;
    return std.mem.print(buffer, "{d:.0}%", .{clamped * 100}) catch unreachable;
}

/// "3 h 20 min", "5 min", "2 d 4 h" for a duration in milliseconds. Negative is "now".
pub fn duration(buffer: *[TEXT_MAX]u8, ms: i64) []const u8 {
    if (ms <= 0) return "now";
    const minutes = @divTrunc(ms, 60_000);
    if (minutes < 60) {
        return std.mem.print(buffer, "{d} min", .{@max(minutes, 1)}) catch unreachable;
    }
    const hours = @divTrunc(minutes, 60);
    if (hours < 48) {
        return std.mem.print(buffer, "{d} h {d} min", .{ hours, @rem(minutes, 60) }) catch
            unreachable;
    }
    return std.mem.print(buffer, "{d} d {d} h", .{ @divTrunc(hours, 24), @rem(hours, 24) }) catch
        unreachable;
}

test "usage format: money, tokens, percent and duration" {
    var buffer: [TEXT_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("$1.25", money(&buffer, 1.25));
    try std.testing.expectEqualStrings("$0.00", money(&buffer, 0));
    try std.testing.expectEqualStrings("<$0.01", money(&buffer, 0.001));
    try std.testing.expectEqualStrings("999", tokens(&buffer, 999));
    try std.testing.expectEqualStrings("12.5K", tokens(&buffer, 12_500));
    try std.testing.expectEqualStrings("450K", tokens(&buffer, 450_000));
    try std.testing.expectEqualStrings("1.2M", tokens(&buffer, 1_200_000));
    try std.testing.expectEqualStrings("3.4B", tokens(&buffer, 3_400_000_000));
    try std.testing.expectEqualStrings("40%", percent(&buffer, 0.4));
    try std.testing.expectEqualStrings("100%", percent(&buffer, 1.7));
    try std.testing.expectEqualStrings("5 min", duration(&buffer, 5 * 60_000));
    try std.testing.expectEqualStrings("3 h 20 min", duration(&buffer, 200 * 60_000));
    try std.testing.expectEqualStrings("2 d 4 h", duration(&buffer, 52 * 3_600_000));
    try std.testing.expectEqualStrings("now", duration(&buffer, -1));
}
