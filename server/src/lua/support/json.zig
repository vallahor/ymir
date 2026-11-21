//! JSON text of numbers and strings (invalid UTF-8 becomes U+FFFD), and the JSON token checks of
//! json.decode.
const std = @import("std");
const Allocator = std.mem.Allocator;
const NUMBER_TEXT_MAX = @import("text.zig").NUMBER_TEXT_MAX;
const is_print = @import("unicode_print.zig").is_print;

/// U+FFFD in UTF-8: strings.to_valid_utf8's REPLACEMENT for each run of invalid bytes.
pub const REPLACEMENT = "\u{FFFD}";

/// The length of the valid UTF-8 sequence at s[i], or null: a byte of an invalid one (overlong,
/// a surrogate, past U+10FFFF or cut short).
pub fn utf8_len(s: []const u8, i: usize) ?u3 {
    std.debug.assert(i < s.len);
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
    if (i + n > s.len) return null;
    _ = std.unicode.utf8Decode(s[i..][0..n]) catch return null;
    return n;
}

/// s with each run of invalid UTF-8 bytes as one U+FFFD, or null
/// when s is valid.
pub fn valid_utf8(gpa: Allocator, s: []const u8) Allocator.Error!?[]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return null;
    var out: std.ArrayList(u8) = try .initCapacity(gpa, s.len + REPLACEMENT.len);
    var bad = false;
    var i: usize = 0;
    while (i < s.len) {
        const n = utf8_len(s, i) orelse {
            if (!bad) try out.appendSlice(gpa, REPLACEMENT);
            bad = true;
            i += 1;
            continue;
        };
        bad = false;
        try out.appendSlice(gpa, s[i..][0..n]);
        i += n;
    }
    return out.items;
}

const HEX_DIGITS = "0123456789abcdef";

fn write_u16_escape(gpa: Allocator, out: *std.ArrayList(u8), c: u16) Allocator.Error!void {
    const e = [6]u8{ '\\', 'u', HEX_DIGITS[c >> 12], HEX_DIGITS[(c >> 8) & 0xF], HEX_DIGITS[(c >> 4) & 0xF], HEX_DIGITS[c & 0xF] };
    try out.appendSlice(gpa, &e);
}

/// s as a quoted JSON string: invalid UTF-8 runs as U+FFFD, '"' and '\\' escaped, \b \f \n \r
/// \t, other control and not printable runes as \u escapes (a UTF-16 pair past U+FFFF), every
/// other rune as it is.
pub fn write_string(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, s.len + 2);
    out.appendAssumeCapacity('"');
    var bad = false;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            bad = false;
            i += 1;
            switch (c) {
                '"', '\\' => try out.appendSlice(gpa, &.{ '\\', c }),
                0x08 => try out.appendSlice(gpa, "\\b"),
                0x0C => try out.appendSlice(gpa, "\\f"),
                '\n' => try out.appendSlice(gpa, "\\n"),
                '\r' => try out.appendSlice(gpa, "\\r"),
                '\t' => try out.appendSlice(gpa, "\\t"),
                0x20...'!', '#'...'[', ']'...0x7E => try out.append(gpa, c),
                else => try write_u16_escape(gpa, out, c),
            }
            continue;
        }
        const n = utf8_len(s, i) orelse {
            if (!bad) try out.appendSlice(gpa, REPLACEMENT);
            bad = true;
            i += 1;
            continue;
        };
        bad = false;
        const r = std.unicode.utf8Decode(s[i..][0..n]) catch unreachable;
        if (is_print(r)) {
            try out.appendSlice(gpa, s[i..][0..n]);
        } else if (r <= 0xFFFF) {
            try write_u16_escape(gpa, out, @intCast(r));
        } else {
            const v = r - 0x10000;
            try write_u16_escape(gpa, out, @intCast(0xD800 + (v >> 10)));
            try write_u16_escape(gpa, out, @intCast(0xDC00 + (v & 0x3FF)));
        }
        i += n;
    }
    try out.append(gpa, '"');
}

/// A float as the JSON encoder of print writes it:
/// the shortest digits, scientific when |f| < 1e-6 or >= 1e21 (exponent of at least two
/// digits, with its sign), else fixed; ".0" when neither '.' nor 'e' is in it. null: not finite.
pub fn json_float_text(buf: *[NUMBER_TEXT_MAX]u8, f: f64) ?[]const u8 {
    if (std.math.isNan(f) or std.math.isInf(f)) return null;
    var tmp: [std.fmt.float.min_buffer_size]u8 = undefined;
    const sci = std.fmt.float.render(&tmp, @abs(f), .{ .mode = .scientific }) catch unreachable;
    // sci: "D.DDDDeX" or "De-X".
    var digits: [24]u8 = undefined;
    var count: usize = 0;
    const e_at = std.mem.findScalar(u8, sci, 'e').?;
    for (sci[0..e_at]) |c| {
        if (c == '.') continue;
        digits[count] = c;
        count += 1;
    }
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    // Trailing zeros are not digits of the shortest form (only "0" itself).
    while (count > 1 and digits[count - 1] == '0') count -= 1;
    var at: usize = 0;
    if (std.math.signbit(f)) {
        buf[at] = '-';
        at += 1;
    }
    const a = @abs(f);
    if (a != 0 and (a < 1e-6 or a >= 1e21)) {
        buf[at] = digits[0];
        at += 1;
        if (count > 1) {
            buf[at] = '.';
            at += 1;
            @memcpy(buf[at..][0 .. count - 1], digits[1..count]);
            at += count - 1;
        }
        buf[at] = 'e';
        buf[at + 1] = if (exp < 0) '-' else '+';
        at += 2;
        const ue: u32 = @abs(exp);
        if (ue >= 100) {
            buf[at] = @intCast('0' + ue / 100);
            at += 1;
        }
        buf[at] = @intCast('0' + (ue / 10) % 10);
        buf[at + 1] = @intCast('0' + ue % 10);
        return buf[0 .. at + 2];
    }
    const point: i32 = if (a == 0) 1 else exp + 1; // digits before the decimal point
    if (point > 0) {
        const p: usize = @intCast(point);
        for (0..p) |i| {
            buf[at] = if (i < count) digits[i] else '0';
            at += 1;
        }
        if (count > p) {
            buf[at] = '.';
            at += 1;
            @memcpy(buf[at..][0 .. count - p], digits[p..count]);
            at += count - p;
            return buf[0..at];
        }
    } else {
        buf[at] = '0';
        buf[at + 1] = '.';
        at += 2;
        const lead: usize = @intCast(-point);
        @memset(buf[at..][0..lead], '0');
        at += lead;
        @memcpy(buf[at..][0..count], digits[0..count]);
        return buf[0 .. at + count];
    }
    buf[at] = '.';
    buf[at + 1] = '0';
    return buf[0 .. at + 2];
}

test "write_string escapes and repairs strings" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const cases = [_]struct { s: []const u8, json: []const u8 }{
        .{ .s = "a\xff\xfeb", .json = "\"a\u{FFFD}b\"" },
        .{ .s = "\xed\xa0\x80x", .json = "\"\u{FFFD}x\"" },
        .{ .s = "\xe2\x82z", .json = "\"\u{FFFD}z\"" },
        .{ .s = "\x01\x7f\x08\x0c\n\r\t\"\\/", .json = "\"\\u0001\\u007f\\b\\f\\n\\r\\t\\\"\\\\/\"" },
        .{ .s = "\u{300}\u{345}\u{2028}\u{a0}\u{ad}\u{1F600}\u{e9}", .json = "\"\\u0300\u{345}\\u2028\\u00a0\\u00ad\u{1F600}\u{e9}\"" },
        .{ .s = "\u{E0001}", .json = "\"\\udb40\\udc01\"" },
    };
    for (cases) |c| {
        out.clearRetainingCapacity();
        try write_string(gpa, &out, c.s);
        try std.testing.expectEqualStrings(c.json, out.items);
    }
}

test "json_float_text writes the shortest float text" {
    var buf: [NUMBER_TEXT_MAX]u8 = undefined;
    const cases = [_]struct { f: f64, s: []const u8 }{
        .{ .f = 1.5, .s = "1.5" },
        .{ .f = 1e100, .s = "1e+100" },
        .{ .f = 1e15, .s = "1000000000000000.0" },
        .{ .f = 9007199254740992.0, .s = "9007199254740992.0" },
        .{ .f = 9223372036854775808.0, .s = "9223372036854776000.0" },
        .{ .f = -0.0, .s = "-0.0" },
        .{ .f = 100.0, .s = "100.0" },
        .{ .f = 0.1, .s = "0.1" },
        .{ .f = 1.0 / 3.0, .s = "0.3333333333333333" },
        .{ .f = 123456789012345.0, .s = "123456789012345.0" },
        .{ .f = -1e-300, .s = "-1e-300" },
        .{ .f = 5e-324, .s = "5e-324" },
        .{ .f = 0.01, .s = "0.01" },
        .{ .f = 1e-7, .s = "1e-07" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c.s, json_float_text(&buf, c.f).?);
    try std.testing.expect(json_float_text(&buf, std.math.inf(f64)) == null);
}

// ---- decoding: the tokens of RFC 8259 JSON and the preflight checks ----

/// The longest JSON text.
pub const DECODE_TEXT_MAX = 1 << 20;
pub const DECODE_DEPTH_MAX = 64;

pub const TokenKind = enum(u8) {
    eof,
    null,
    false,
    true,
    ident,
    integer,
    float,
    string,
    colon,
    comma,
    open_brace,
    close_brace,
    open_bracket,
    close_bracket,
    /// A token the tokenizer reports with an error (an illegal byte, a bad number or string).
    invalid,
};

pub const Token = struct { kind: TokenKind, start: u32, end: u32 };

/// The offset of the first token: a leading byte order mark is skipped (make_tokenizer).
pub fn first_offset(s: []const u8) u32 {
    return if (std.mem.startsWith(u8, s, "\u{FEFF}")) 3 else 0;
}

fn digits_end(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    return i;
}

fn is_alnum(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The next token at `at.*` (get_token with spec .JSON and parse_integers), and `at.*` past it.
pub fn next_token(s: []const u8, at: *u32) Token {
    var i: usize = at.*;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            ' ', '\t', '\n', '\r', 0x0B, 0x0C => {},
            else => break,
        }
    }
    const start: u32 = @intCast(i);
    if (i >= s.len) {
        at.* = start;
        return .{ .kind = .eof, .start = start, .end = start };
    }
    var end = i + 1;
    const kind: TokenKind = switch (s[i]) {
        ',' => .comma,
        ':' => .colon,
        '{' => .open_brace,
        '}' => .close_brace,
        '[' => .open_bracket,
        ']' => .close_bracket,
        '"' => blk: {
            const r = string_end(s, i);
            end = r.end;
            break :blk if (r.closed and valid_string_literal(s[i + 1 .. end - 1])) .string else .invalid;
        },
        'A'...'Z', 'a'...'z', '_' => blk: {
            while (end < s.len and is_alnum(s[end])) end += 1;
            const word = s[i..end];
            if (std.mem.eql(u8, word, "null")) break :blk .null;
            if (std.mem.eql(u8, word, "false")) break :blk .false;
            if (std.mem.eql(u8, word, "true")) break :blk .true;
            break :blk .ident;
        },
        '-', '0'...'9' => blk: {
            if (s[i] == '-' and (end >= s.len or s[end] < '0' or s[end] > '9')) break :blk .invalid;
            const r = scan_decimal(s, i);
            end = r.end;
            break :blk r.kind;
        },
        else => .invalid,
    };
    at.* = @intCast(end);
    return .{ .kind = kind, .start = start, .end = @intCast(end) };
}

/// scan_decimal: the number at s[start], a digit or '-' then a digit; .invalid when JSON does
/// not allow it (a leading zero, a dot or an exponent without digits).
fn scan_decimal(s: []const u8, start: usize) struct { end: usize, kind: TokenKind } {
    var i = start + 1;
    var first = s[start];
    var int_digits: usize = 1;
    if (first == '-') {
        first = s[i];
        int_digits = 0;
    }
    var end = digits_end(s, i);
    int_digits += end - i;
    var kind: TokenKind = .integer;
    var dot_ok = true;
    var exp_ok = true;
    if (end < s.len and s[end] == '.') {
        kind = .float;
        const e = digits_end(s, end + 1);
        dot_ok = e > end + 1;
        end = e;
    }
    if (end < s.len and (s[end] == 'e' or s[end] == 'E')) {
        kind = .float;
        end += 1;
        if (end < s.len and (s[end] == '+' or s[end] == '-')) end += 1;
        i = end;
        end = digits_end(s, end);
        exp_ok = end > i;
    }
    const valid = (first != '0' or int_digits == 1) and dot_ok and exp_ok;
    return .{ .end = end, .kind = if (valid) kind else .invalid };
}

/// string_token_end: past the closing quote of the string at s[start], or at the newline or end
/// that leaves it open. A backslash hides the byte after it.
fn string_end(s: []const u8, start: usize) struct { end: usize, closed: bool } {
    var i = start + 1;
    while (i < s.len) {
        switch (s[i]) {
            '\n' => return .{ .end = i, .closed = false },
            '"' => return .{ .end = i + 1, .closed = true },
            '\\' => i += 2,
            else => i += 1,
        }
    }
    return .{ .end = s.len, .closed = false };
}

/// is_valid_string_literal (JSON) on the bytes between the quotes; the input is valid UTF-8.
fn valid_string_literal(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '"' or c < ' ') return false;
        if (c != '\\') {
            i += 1;
            continue;
        }
        i += 1;
        if (i >= s.len) return false;
        switch (s[i]) {
            '"', '\'', '\\', '/', 'b', 'n', 'r', 't', 'f' => i += 1,
            'u' => {
                if (s.len - i - 1 < 4) return false;
                for (s[i + 1 ..][0..4]) |h| if (!std.ascii.isAlphanumeric(h)) return false;
                i += 5;
            },
            else => return false,
        }
    }
    return true;
}

const SURROGATE_HIGH = 0xD800;
const SURROGATE_LOW = 0xDC00;
const SURROGATE_END = 0xDFFF;

fn hex4(s: []const u8) ?u32 {
    if (s.len < 4) return null;
    return std.fmt.parseInt(u32, s[0..4], 16) catch null;
}

/// false for a string token whose escapes json.decode rejects (\' , a \u
/// that is no hex number, an unpaired UTF-16 surrogate).
pub fn surrogates_ok(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\') continue;
        i += 1;
        if (i >= s.len) return false;
        if (s[i] != 'u') {
            switch (s[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => continue,
                else => return false,
            }
        }
        if (i + 4 >= s.len) return false;
        const hi = hex4(s[i + 1 ..]) orelse return false;
        i += 4;
        if (hi >= SURROGATE_LOW and hi <= SURROGATE_END) return false;
        if (hi >= SURROGATE_HIGH and hi < SURROGATE_LOW) {
            if (i + 6 >= s.len or s[i + 1] != '\\' or s[i + 2] != 'u') return false;
            const lo = hex4(s[i + 3 ..]) orelse return false;
            if (lo < SURROGATE_LOW or lo > SURROGATE_END) return false;
            i += 6;
        }
    }
    return true;
}

/// json_preflight: the policy error for JSON text s, or null when the parser may read it.
pub fn preflight(s: []const u8) ?[]const u8 {
    if (s.len > DECODE_TEXT_MAX or !std.unicode.utf8ValidateSlice(s)) return "invalid or oversized JSON text";
    for (s) |c| {
        if (c < 0x20 and c != '\t' and c != '\r' and c != '\n') return "invalid or oversized JSON text";
    }
    var at = first_offset(s);
    var depth: u32 = 0;
    // Each token but the last moves past at least one byte.
    for (0..s.len + 1) |_| {
        const t = next_token(s, &at);
        switch (t.kind) {
            .eof => return null,
            .invalid => return "invalid JSON token",
            .open_brace, .open_bracket => {
                depth += 1;
                if (depth > DECODE_DEPTH_MAX) return "JSON depth limit";
            },
            .close_brace, .close_bracket => {
                if (depth == 0) return "invalid JSON nesting";
                depth -= 1;
            },
            .string => if (!surrogates_ok(s[t.start..t.end])) return "JSON Unicode/escape policy",
            else => {},
        }
    }
    unreachable;
}

/// unquote_escapes (JSON): the bytes of the string token text `quoted` (checked by preflight)
/// appended to out.
pub fn unquote(gpa: Allocator, out: *std.ArrayList(u8), quoted: []const u8) Allocator.Error!void {
    std.debug.assert(quoted.len >= 2);
    const s = quoted[1 .. quoted.len - 1];
    try out.ensureUnusedCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c != '\\') {
            out.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        const e = s[i + 1];
        i += 2;
        switch (e) {
            'b' => out.appendAssumeCapacity(0x08),
            'f' => out.appendAssumeCapacity(0x0C),
            'r' => out.appendAssumeCapacity('\r'),
            't' => out.appendAssumeCapacity('\t'),
            'n' => out.appendAssumeCapacity('\n'),
            'u' => {
                var r: u21 = @intCast(hex4(s[i..]).?);
                i += 4;
                if (r >= SURROGATE_HIGH and r < SURROGATE_LOW and i + 6 <= s.len and s[i] == '\\' and s[i + 1] == 'u') {
                    if (hex4(s[i + 2 ..])) |lo| {
                        if (lo >= SURROGATE_LOW and lo <= SURROGATE_END) {
                            r = @intCast(0x10000 + ((r - SURROGATE_HIGH) << 10) + (lo - SURROGATE_LOW));
                            i += 6;
                        }
                    }
                }
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(r, &buf) catch unreachable; // preflight: no lone surrogate
                out.appendSliceAssumeCapacity(buf[0..n]);
            },
            else => out.appendAssumeCapacity(e),
        }
    }
}

test "preflight follows the JSON tokens and the escape rules" {
    const expect = std.testing.expect;
    try expect(preflight("{\"a\":[1,2.5,-0,1E-2,true,null]}") == null);
    try expect(preflight("{bad}") == null); // an ident is a token; the parser rejects it
    try std.testing.expectEqualStrings("invalid JSON token", preflight("01").?);
    try std.testing.expectEqualStrings("invalid JSON token", preflight("1.").?);
    try std.testing.expectEqualStrings("invalid JSON token", preflight("'a'").?);
    try std.testing.expectEqualStrings("invalid JSON token", preflight("\"a\\x\"").?);
    try std.testing.expectEqualStrings("invalid JSON nesting", preflight("]").?);
    try std.testing.expectEqualStrings("JSON Unicode/escape policy", preflight("\"\\ud800\"").?);
    try std.testing.expectEqualStrings("invalid or oversized JSON text", preflight("\x01").?);
    try std.testing.expectEqualStrings("JSON depth limit", preflight(&@as([65]u8, @splat('['))).?);
}

test "unquote combines surrogate pairs" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try unquote(gpa, &out, "\"\\u0041\\u00e9\\ud83d\\ude00\\n\"");
    try std.testing.expectEqualStrings("A\u{e9}\u{1F600}\n", out.items);
}
