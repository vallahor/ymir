//! JSON text scanning (RFC 8259): token ends, whole-value validation and string unescaping.
//! Every scan works on one slice and never allocates; nesting is limited to `DEPTH_MAX`.

const std = @import("std");
const assert = std.debug.assert;

/// The deepest nesting of objects and arrays that a scan accepts.
pub const DEPTH_MAX: u32 = 64;

pub const Error = error{ SyntaxError, TooDeep };

/// The JSON kind of a value, read from its first byte.
pub const Kind = enum { object, array, string, number, true, false, null };

pub fn skip_whitespace(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len) : (index += 1) {
        switch (text[index]) {
            ' ', '\t', '\n', '\r' => {},
            else => break,
        }
    }
    return index;
}

pub fn kind_of(first: u8) ?Kind {
    return switch (first) {
        '{' => .object,
        '[' => .array,
        '"' => .string,
        't' => .true,
        'f' => .false,
        'n' => .null,
        '-', '0'...'9' => .number,
        else => null,
    };
}

pub const StringEnd = struct {
    /// The index after the closing quote.
    end: usize,
    /// The string holds at least one escape, so its text differs from its bytes.
    escaped: bool,
};

/// The end of the string token at `start` (its opening quote).
pub fn string_end(text: []const u8, start: usize) Error!StringEnd {
    assert(start < text.len);
    assert(text[start] == '"');
    var escaped = false;
    var index = start + 1;
    while (index < text.len) {
        const c = text[index];
        if (c == '"') return .{ .end = index + 1, .escaped = escaped };
        if (c < 0x20) return error.SyntaxError;
        if (c != '\\') {
            index += 1;
            continue;
        }
        escaped = true;
        if (index + 1 >= text.len) return error.SyntaxError;
        switch (text[index + 1]) {
            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => index += 2,
            'u' => {
                if (index + 6 > text.len) return error.SyntaxError;
                for (text[index + 2 .. index + 6]) |digit| {
                    if (!std.ascii.isHex(digit)) return error.SyntaxError;
                }
                index += 6;
            },
            else => return error.SyntaxError,
        }
    }
    return error.SyntaxError;
}

/// The end of the number token at `start`.
pub fn number_end(text: []const u8, start: usize) Error!usize {
    var index = start;
    if (index < text.len and text[index] == '-') index += 1;
    if (index >= text.len) return error.SyntaxError;
    if (text[index] == '0') {
        index += 1;
    } else if (text[index] >= '1' and text[index] <= '9') {
        index = digits_end(text, index);
    } else return error.SyntaxError;
    if (index < text.len and text[index] == '.') {
        const fraction = index + 1;
        index = digits_end(text, fraction);
        if (index == fraction) return error.SyntaxError;
    }
    if (index < text.len and (text[index] == 'e' or text[index] == 'E')) {
        index += 1;
        if (index < text.len and (text[index] == '+' or text[index] == '-')) index += 1;
        const exponent = index;
        index = digits_end(text, exponent);
        if (index == exponent) return error.SyntaxError;
    }
    return index;
}

fn digits_end(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len and text[index] >= '0' and text[index] <= '9') index += 1;
    return index;
}

/// The end of the literal `word` (true, false or null) at `start`.
pub fn literal_end(text: []const u8, start: usize, word: []const u8) Error!usize {
    if (!std.mem.startsWith(u8, text[start..], word)) return error.SyntaxError;
    return start + word.len;
}

/// The end of the JSON value that starts at `start` (its first byte, no whitespace before it).
/// The whole value is validated.
pub fn value_end(text: []const u8, start: usize) Error!usize {
    var stack: [DEPTH_MAX]Kind = undefined;
    var depth: u32 = 0;
    var index = start;
    // Each pass reads one value and then closes the containers that end after it. Every pass
    // moves `index` forward, so text.len + 1 passes bound the loop.
    var pass: usize = 0;
    while (pass <= text.len) : (pass += 1) {
        if (index >= text.len) return error.SyntaxError;
        switch (text[index]) {
            '{', '[' => |open| {
                if (depth == DEPTH_MAX) return error.TooDeep;
                const kind: Kind = if (open == '{') .object else .array;
                const close: u8 = if (open == '{') '}' else ']';
                index = skip_whitespace(text, index + 1);
                if (index < text.len and text[index] == close) {
                    index += 1;
                } else {
                    stack[depth] = kind;
                    depth += 1;
                    if (kind == .object) index = try key_end(text, index);
                    continue;
                }
            },
            '"' => index = (try string_end(text, index)).end,
            't' => index = try literal_end(text, index, "true"),
            'f' => index = try literal_end(text, index, "false"),
            'n' => index = try literal_end(text, index, "null"),
            '-', '0'...'9' => index = try number_end(text, index),
            else => return error.SyntaxError,
        }
        while (depth > 0) {
            index = skip_whitespace(text, index);
            if (index >= text.len) return error.SyntaxError;
            const top = stack[depth - 1];
            const close: u8 = if (top == .object) '}' else ']';
            if (text[index] == ',') {
                index = skip_whitespace(text, index + 1);
                if (top == .object) index = try key_end(text, index);
                break;
            }
            if (text[index] != close) return error.SyntaxError;
            depth -= 1;
            index += 1;
        } else return index;
    }
    return error.SyntaxError;
}

/// Reads `"key"` and its colon at `start`; returns the start of the member's value.
fn key_end(text: []const u8, start: usize) Error!usize {
    if (start >= text.len or text[start] != '"') return error.SyntaxError;
    const key = try string_end(text, start);
    const colon = skip_whitespace(text, key.end);
    if (colon >= text.len or text[colon] != ':') return error.SyntaxError;
    return skip_whitespace(text, colon + 1);
}

/// Writes the text of a string token's inside (without quotes, validated by `string_end`) to
/// `out` and returns its length. `out.len >= inner.len` always suffices. A lone surrogate
/// escape becomes U+FFFD.
pub fn unescape(inner: []const u8, out: []u8) usize {
    assert(out.len >= inner.len);
    var index: usize = 0;
    var count: usize = 0;
    while (index < inner.len) {
        const c = inner[index];
        if (c != '\\') {
            out[count] = c;
            count += 1;
            index += 1;
            continue;
        }
        const escape = inner[index + 1];
        if (escape != 'u') {
            out[count] = switch (escape) {
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => escape,
            };
            count += 1;
            index += 2;
            continue;
        }
        var code_point: u21 = hex4(inner[index + 2 .. index + 6]);
        index += 6;
        if (code_point >= 0xd800 and code_point <= 0xdbff) {
            const pair = index + 6 <= inner.len and inner[index] == '\\' and
                inner[index + 1] == 'u';
            const low: u21 = if (pair) hex4(inner[index + 2 .. index + 6]) else 0;
            if (low >= 0xdc00 and low <= 0xdfff) {
                code_point = 0x10000 + ((code_point - 0xd800) << 10) + (low - 0xdc00);
                index += 6;
            } else code_point = 0xfffd;
        } else if (code_point >= 0xdc00 and code_point <= 0xdfff) code_point = 0xfffd;
        count += std.unicode.utf8Encode(code_point, out[count..]) catch unreachable;
    }
    return count;
}

fn hex4(digits: []const u8) u21 {
    assert(digits.len == 4);
    return std.fmt.parseInt(u16, digits, 16) catch unreachable;
}

const testing = std.testing;

test "scan: value ends and errors" {
    const cases = [_]struct { text: []const u8, end: ?usize }{
        .{ .text = "{}", .end = 2 },
        .{ .text = "{\"a\":[1,2,{\"b\":null}]} x", .end = 22 },
        .{ .text = "[ ]", .end = 3 },
        .{ .text = "-0.5e+3,", .end = 7 },
        .{ .text = "\"a\\u00e9\\n\"", .end = 11 },
        .{ .text = "{\"a\":}", .end = null },
        .{ .text = "[1,]", .end = null },
        .{ .text = "01", .end = 1 },
        .{ .text = "\"\x01\"", .end = null },
        .{ .text = "\"\\x\"", .end = null },
        .{ .text = "tru", .end = null },
        .{ .text = "{\"a\" 1}", .end = null },
        .{ .text = "1.", .end = null },
    };
    for (cases) |case| {
        if (case.end) |end| {
            try testing.expectEqual(end, try value_end(case.text, 0));
        } else {
            try testing.expectError(error.SyntaxError, value_end(case.text, 0));
        }
    }
}

test "scan: nesting stops at DEPTH_MAX" {
    var text: [DEPTH_MAX * 2 + 2]u8 = undefined;
    @memset(text[0 .. DEPTH_MAX + 1], '[');
    @memset(text[DEPTH_MAX + 1 ..], ']');
    try testing.expectError(error.TooDeep, value_end(&text, 0));
    try testing.expectEqual(@as(usize, DEPTH_MAX * 2), try value_end(text[1 .. text.len - 1], 0));
}

test "scan: unescape" {
    const inner = "a\\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\\ud83d\\ude00\\udc00x";
    var out: [inner.len]u8 = undefined;
    const count = unescape(inner, &out);
    try testing.expectEqualStrings("a\"\\/\x08\x0c\n\r\té\u{1f600}\u{fffd}x", out[0..count]);
}
