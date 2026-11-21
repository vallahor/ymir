//! Text helpers: number texts.
const std = @import("std");
const assert = std.debug.assert;

extern "c" fn snprintf(buf: [*]u8, size: usize, format: [*:0]const u8, ...) c_int;

/// Room for any number text.
pub const NUMBER_TEXT_MAX = 64;

/// Lua's "%.14g" with ".0" when the text looks like an integer; inf, -inf, nan, -nan as C prints
/// them. The text is in `buf`.
pub fn float_text(buf: *[NUMBER_TEXT_MAX]u8, f: f64) []const u8 {
    const n: usize = @intCast(snprintf(buf, buf.len, "%.14g", f));
    assert(n + 2 < buf.len);
    for (buf[0..n]) |c| {
        if (c != '-' and !(c >= '0' and c <= '9')) return buf[0..n];
    }
    buf[n] = '.';
    buf[n + 1] = '0';
    return buf[0 .. n + 2];
}

test "float_text matches Lua tostring" {
    var buf: [NUMBER_TEXT_MAX]u8 = undefined;
    const cases = [_]struct { f: f64, s: []const u8 }{
        .{ .f = 1.5, .s = "1.5" },
        .{ .f = 1e100, .s = "1e+100" },
        .{ .f = std.math.inf(f64), .s = "inf" },
        .{ .f = -std.math.inf(f64), .s = "-inf" },
        .{ .f = -0.0, .s = "-0.0" },
        .{ .f = 9223372036854775808.0, .s = "9.2233720368548e+18" },
        .{ .f = 1e15, .s = "1e+15" },
        .{ .f = 100.0, .s = "100.0" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c.s, float_text(&buf, c.f));
    try std.testing.expectEqualStrings("nan", float_text(&buf, std.math.nan(f64)));
}
