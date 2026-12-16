//! The reader of the config files that the user writes (`.ymir/checks.json`, `.ymir/notes.json`
//! and the settings files): JSON5 (https://json5.org/). Plain JSON gives the same
//! `std.json.Value` as `std.json.parseFromSliceLeaky(std.json.Value, ...)`. The server writes
//! plain JSON.
//!
//! The JSON5 forms: `//` and `/* */` comments; one trailing comma in an object or an array;
//! unquoted keys (ASCII letters, digits, `_` and `$`, not a leading digit; also `null`, `true`,
//! `false`, `Infinity` and `NaN`); single-quoted strings; the escapes `\'`, `\v`, `\0`, `\xHH`, an
//! escaped line break (LF, CR, CRLF, U+2028, U+2029) and any other escaped character as itself;
//! hexadecimal integers; a leading or a trailing decimal point; a plus sign; `Infinity` and `NaN`
//! with an optional sign; the JSON5 white space (vertical tab, form feed, U+00A0, U+1680,
//! U+2000 to U+200A, U+2028, U+2029, U+202F, U+205F, U+3000, U+FEFF). In a string, a raw control
//! character other than CR and LF is kept. A text that is not valid UTF-8 is `InvalidUtf8`.
//!
//! Numbers follow std.json: a decimal integer outside i64 is a `number_string`, a hexadecimal
//! one is `NumberOutOfRange`, and `-0` is a float. A text over `bytes_max` is `TooLarge`.

const std = @import("std");
const assert = std.debug.assert;
const Value = std.json.Value;

/// The largest text that is read by default.
pub const BYTES_MAX_DEFAULT: u32 = 4 * 1024 * 1024;
/// The largest `bytes_max`: every offset fits a u32 with room to look a few bytes ahead.
pub const BYTES_MAX_LIMIT: u32 = 1 << 30;
/// The deepest nesting of objects and arrays by default.
pub const DEPTH_MAX_DEFAULT: u32 = 128;

pub const Options = struct {
    bytes_max: u32 = BYTES_MAX_DEFAULT,
    depth_max: u32 = DEPTH_MAX_DEFAULT,
    /// False: `Infinity` and `NaN` are `InvalidNumber`, for values that go on as plain JSON.
    non_finite: bool = true,
};

pub const Error = error{
    OutOfMemory,
    /// The text is longer than `bytes_max`.
    TooLarge,
    /// Objects and arrays nest deeper than `depth_max`.
    TooDeep,
    /// A token where it cannot stand: no value where a value must be, no `,` or closing
    /// bracket after a value, or text after the value.
    UnexpectedToken,
    /// No key (a name or a string) where an object member must start.
    ExpectedKey,
    /// No `:` after a key.
    ExpectedColon,
    DuplicateKey,
    InvalidNumber,
    /// A hexadecimal integer outside i64.
    NumberOutOfRange,
    InvalidString,
    /// A byte sequence that is not UTF-8, in a string, a comment or anywhere else.
    InvalidUtf8,
};

/// Where the error is: 1-based line and byte column. `key`: the key of a `DuplicateKey`.
pub const Diagnostics = struct {
    line: u32 = 1,
    column: u32 = 1,
    key: []const u8 = "",
};

/// A short reason for the user, for `path:line: <reason>`.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.TooLarge => "the text is too large",
        error.TooDeep => "objects and arrays nest too deep",
        error.UnexpectedToken => "unexpected token",
        error.ExpectedKey => "a key expected",
        error.ExpectedColon => "':' expected",
        error.DuplicateKey => "a key twice",
        error.InvalidNumber => "not a valid number",
        error.NumberOutOfRange => "a number out of range",
        error.InvalidString => "not a valid string",
        error.InvalidUtf8 => "not valid UTF-8",
    };
}

/// The value of `text`. Strings, keys and containers live in `arena` (free it whole, as with
/// `std.json.parseFromSliceLeaky`). No recursion: the open containers are a stack of
/// `options.depth_max` frames.
pub fn parse(
    arena: std.mem.Allocator,
    text: []const u8,
    options: Options,
    diagnostics: ?*Diagnostics,
) Error!Value {
    assert(options.depth_max >= 1);
    assert(options.bytes_max <= BYTES_MAX_LIMIT);
    if (text.len > options.bytes_max) return error.TooLarge;
    if (first_invalid_utf8(text)) |at| return fail(diagnostics, text, at, error.InvalidUtf8);
    const stack = try arena.alloc(Frame, options.depth_max);
    var depth: u32 = 0;
    var token = next_token(text, 0);
    var value: Value = .null;
    var state: State = .value;
    // Each token is at least one byte, and each token takes at most three passes (an element
    // start, its value, its comma or end), so 3 * (text.len + 1) passes bound the loop.
    const passes_max = 3 * (text.len + 2);
    var pass: usize = 0;
    while (pass < passes_max) : (pass += 1) {
        switch (state) {
            .value => {
                if (token.bad) return fail(diagnostics, text, token.start, bad_error(token.kind));
                switch (token.kind) {
                    .null => value = .null,
                    .true => value = .{ .bool = true },
                    .false => value = .{ .bool = false },
                    .infinity, .nan => {
                        if (!options.non_finite)
                            return fail(diagnostics, text, token.start, error.InvalidNumber);
                        value = .{ .float = special_float(text[token.start..token.end]) };
                    },
                    .number => value = number_value(
                        arena,
                        text[token.start..token.end],
                    ) catch |err| {
                        return fail(diagnostics, text, token.start, err);
                    },
                    .string => value = .{ .string = try decode_string(
                        arena,
                        text[token.start + 1 .. token.end - 1],
                    ) },
                    .open_brace, .open_bracket => {
                        if (depth == options.depth_max)
                            return fail(diagnostics, text, token.start, error.TooDeep);
                        const object = token.kind == .open_brace;
                        stack[depth] = .{ .container = if (object)
                            .{ .object = .empty }
                        else
                            .{ .array = .empty } };
                        depth += 1;
                        token = next_token(text, token.end);
                        state = if (object) .member else .element;
                        continue;
                    },
                    else => return fail(diagnostics, text, token.start, error.UnexpectedToken),
                }
                token = next_token(text, token.end);
                state = .complete;
            },
            .element => {
                if (token.kind == .close_bracket) {
                    token = next_token(text, token.end);
                    depth -= 1;
                    value = stack[depth].container;
                    state = .complete;
                } else state = .value;
            },
            .member => {
                if (token.kind == .close_brace) {
                    token = next_token(text, token.end);
                    depth -= 1;
                    value = stack[depth].container;
                    state = .complete;
                    continue;
                }
                if (token.bad) return fail(diagnostics, text, token.start, bad_error(token.kind));
                const frame = &stack[depth - 1];
                frame.key_at = token.start;
                frame.key = switch (token.kind) {
                    .string => try decode_string(arena, text[token.start + 1 .. token.end - 1]),
                    .name, .null, .true, .false => try arena.dupe(u8, text[token.start..token.end]),
                    // A signed `-Infinity` is a value, not a name.
                    .infinity, .nan => if (text[token.start] == '+' or text[token.start] == '-')
                        return fail(diagnostics, text, token.start, error.ExpectedKey)
                    else
                        try arena.dupe(u8, text[token.start..token.end]),
                    else => return fail(diagnostics, text, token.start, error.ExpectedKey),
                };
                token = next_token(text, token.end);
                if (token.kind != .colon)
                    return fail(diagnostics, text, token.start, error.ExpectedColon);
                token = next_token(text, token.end);
                state = .value;
            },
            .complete => {
                if (depth == 0) {
                    if (!at_end(text, token))
                        return fail(diagnostics, text, token.start, error.UnexpectedToken);
                    return value;
                }
                const frame = &stack[depth - 1];
                const object = frame.container == .object;
                switch (frame.container) {
                    .array => |*array| try array.append(arena, value),
                    .object => |*members| {
                        const entry = try members.getOrPut(arena, frame.key);
                        if (entry.found_existing) {
                            if (diagnostics) |out| out.key = frame.key;
                            return fail(diagnostics, text, frame.key_at, error.DuplicateKey);
                        }
                        entry.value_ptr.* = value;
                    },
                    else => unreachable,
                }
                const close: Kind = if (object) .close_brace else .close_bracket;
                if (token.kind == .comma) {
                    token = next_token(text, token.end);
                    state = if (object) .member else .element;
                } else if (token.kind == close) {
                    token = next_token(text, token.end);
                    depth -= 1;
                    value = stack[depth].container;
                } else return fail(diagnostics, text, token.start, error.UnexpectedToken);
            },
        }
    }
    unreachable;
}

const State = enum { value, element, member, complete };

/// An open object or array, and for an object the key of the member being read.
const Frame = struct {
    container: Value,
    key: []const u8 = "",
    key_at: u32 = 0,
};

const Kind = enum(u8) {
    eof,
    invalid,
    null,
    false,
    true,
    infinity,
    nan,
    name,
    number,
    string,
    colon,
    comma,
    open_brace,
    close_brace,
    open_bracket,
    close_bracket,
};

const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,
    /// A number or a string that does not follow the grammar.
    bad: bool = false,
};

const WORDS = std.StaticStringMap(Kind).initComptime(.{
    .{ "null", .null },
    .{ "true", .true },
    .{ "false", .false },
    .{ "Infinity", .infinity },
    .{ "NaN", .nan },
});

fn bad_error(kind: Kind) Error {
    return switch (kind) {
        .number => error.InvalidNumber,
        .string => error.InvalidString,
        else => unreachable,
    };
}

fn fail(diagnostics: ?*Diagnostics, text: []const u8, at: u32, err: Error) Error {
    if (diagnostics) |out| {
        const before = text[0..at];
        const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |newline|
            newline + 1
        else
            0;
        out.line = @intCast(1 + std.mem.count(u8, before, "\n"));
        out.column = @intCast(at - line_start + 1);
    }
    return err;
}

/// The text ends at `token`: the end, or NUL bytes only (a NUL reads as the end).
fn at_end(text: []const u8, token: Token) bool {
    if (token.kind != .eof) return false;
    for (text[token.start..]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

/// The token at the first byte after white space and comments from `from`.
fn next_token(text: []const u8, from: u32) Token {
    const space = skip_space(text, from);
    const start = space.at;
    if (!space.closed) return .{ .kind = .invalid, .start = start, .end = start };
    if (start == text.len) return .{ .kind = .eof, .start = start, .end = start };
    const one: Token = .{ .kind = .invalid, .start = start, .end = start + 1 };
    switch (text[start]) {
        0 => return .{ .kind = .eof, .start = start, .end = start },
        ',' => return .{ .kind = .comma, .start = start, .end = start + 1 },
        ':' => return .{ .kind = .colon, .start = start, .end = start + 1 },
        '{' => return .{ .kind = .open_brace, .start = start, .end = start + 1 },
        '}' => return .{ .kind = .close_brace, .start = start, .end = start + 1 },
        '[' => return .{ .kind = .open_bracket, .start = start, .end = start + 1 },
        ']' => return .{ .kind = .close_bracket, .start = start, .end = start + 1 },
        '"', '\'' => {
            return switch (string_end(text, start)) {
                .valid => |end| .{ .kind = .string, .start = start, .end = end },
                .invalid => |end| .{ .kind = .string, .start = start, .end = end, .bad = true },
            };
        },
        'A'...'Z', 'a'...'z', '_', '$' => {
            const end = name_end(text, start + 1);
            return .{
                .kind = WORDS.get(text[start..end]) orelse .name,
                .start = start,
                .end = end,
            };
        },
        '0'...'9', '.' => return number_token(text, start, start),
        '+', '-' => {
            if (start + 1 == text.len) return one;
            switch (text[start + 1]) {
                '0'...'9', '.' => return number_token(text, start, start + 1),
                'I', 'N' => {
                    const end = name_end(text, start + 1);
                    const kind = WORDS.get(text[start + 1 .. end]) orelse return one;
                    if (kind != .infinity and kind != .nan) return one;
                    return .{ .kind = kind, .start = start, .end = end };
                },
                else => return one,
            }
        },
        else => return one,
    }
}

const Space = struct {
    at: u32,
    /// False: a block comment from `at` does not end.
    closed: bool = true,
};

fn skip_space(text: []const u8, from: u32) Space {
    var at = from;
    // Each pass moves `at` forward by at least one byte.
    while (at < text.len) {
        switch (text[at]) {
            ' ', '\t', '\n', '\r', 0x0b, 0x0c => at += 1,
            '/' => {
                if (at + 1 == text.len) return .{ .at = at };
                switch (text[at + 1]) {
                    '/' => at = line_comment_end(text, at + 2),
                    '*' => {
                        const close = std.mem.findPos(
                            u8,
                            text,
                            at + 2,
                            "*/",
                        ) orelse return .{ .at = at, .closed = false };
                        at = @intCast(close + 2);
                    },
                    else => return .{ .at = at },
                }
            },
            0xc2, 0xe1, 0xe2, 0xe3, 0xef => {
                const width = unicode_space_width(text[at..]);
                if (width == 0) return .{ .at = at };
                at += width;
            },
            else => return .{ .at = at },
        }
    }
    return .{ .at = at };
}

/// A line comment ends before a line terminator: LF, CR, U+2028 or U+2029.
fn line_comment_end(text: []const u8, from: u32) u32 {
    var at = from;
    while (at < text.len) : (at += 1) {
        switch (text[at]) {
            '\n', '\r' => return at,
            0xe2 => if (is_line_separator(text[at..])) return at,
            else => {},
        }
    }
    return at;
}

/// U+2028 or U+2029 at the start of `bytes`.
fn is_line_separator(bytes: []const u8) bool {
    return bytes.len >= 3 and bytes[0] == 0xe2 and bytes[1] == 0x80 and (bytes[2] == 0xa8 or
        bytes[2] == 0xa9);
}

/// The width of the JSON5 white space character at the start of `bytes`; 0 for none.
fn unicode_space_width(bytes: []const u8) u32 {
    if (bytes.len >= 2 and bytes[0] == 0xc2 and bytes[1] == 0xa0) return 2;
    if (bytes.len < 3) return 0;
    const second = bytes[1];
    const third = bytes[2];
    const space = switch (bytes[0]) {
        0xe1 => second == 0x9a and third == 0x80,
        0xe2 => (second == 0x80 and ((third >= 0x80 and third <= 0x8a) or third == 0xa8 or
            third == 0xa9 or third == 0xaf)) or
            (second == 0x81 and third == 0x9f),
        0xe3 => second == 0x80 and third == 0x80,
        0xef => second == 0xbb and third == 0xbf,
        else => false,
    };
    return if (space) 3 else 0;
}

fn name_end(text: []const u8, from: u32) u32 {
    var at = from;
    while (at < text.len) : (at += 1) {
        switch (text[at]) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '$' => {},
            else => return at,
        }
    }
    return at;
}

fn digits_end(text: []const u8, from: u32) u32 {
    var at = from;
    while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    return at;
}

/// The number token from `start` (a sign or its first character); `body` is after the sign.
fn number_token(text: []const u8, start: u32, body: u32) Token {
    var at = body;
    if (text[at] == '0' and at + 1 < text.len and (text[at + 1] == 'x' or text[at + 1] == 'X')) {
        at += 2;
        const digits = at;
        while (at < text.len and std.ascii.isHex(text[at])) at += 1;
        return .{ .kind = .number, .start = start, .end = at, .bad = at == digits };
    }
    at = digits_end(text, body);
    const int_digits = at - body;
    var frac_digits: u32 = 0;
    if (at < text.len and text[at] == '.') {
        const fraction = at + 1;
        at = digits_end(text, fraction);
        frac_digits = at - fraction;
    }
    var bad = false;
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        at += 1;
        if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;
        const exponent = at;
        at = digits_end(text, exponent);
        if (at == exponent) bad = true;
    }
    // A leading zero stands alone; a point needs a digit on one side at least.
    if (text[body] == '0' and int_digits > 1) bad = true;
    if (int_digits == 0 and frac_digits == 0) bad = true;
    return .{ .kind = .number, .start = start, .end = at, .bad = bad };
}

/// The end of a string token: valid, or not valid (it does not close, or it has a bad escape).
const StringEnd = union(enum) { valid: u32, invalid: u32 };

/// Where the string token at `text[start]` ends: after its closing quote, or at a raw LF or the
/// end of the text when it does not close (not valid). Checks its escapes.
fn string_end(text: []const u8, start: u32) StringEnd {
    const quote = text[start];
    var valid = true;
    var at = start + 1;
    // Each pass moves `at` forward by at least one byte.
    while (at < text.len) {
        const byte = text[at];
        if (byte == quote) return if (valid) .{ .valid = at + 1 } else .{ .invalid = at + 1 };
        switch (byte) {
            '\n' => return .{ .invalid = at },
            '\r' => {
                valid = false;
                at += 1;
            },
            '\\' => {
                if (at + 1 == text.len) break;
                switch (text[at + 1]) {
                    '0' => if (at + 2 < text.len and std.ascii.isDigit(text[at + 2])) {
                        valid = false;
                    },
                    '1'...'9' => valid = false,
                    'x' => if (!hex_run(text, at + 2, 2)) {
                        valid = false;
                    },
                    'u' => if (!hex_run(text, at + 2, 4)) {
                        valid = false;
                    },
                    '\r' => if (at + 2 < text.len and text[at + 2] == '\n') {
                        at += 1;
                    },
                    else => {},
                }
                // The escaped byte: a quote, a backslash or a line break does not end the string.
                at += 2;
            },
            else => at += 1,
        }
    }
    return .{ .invalid = @intCast(text.len) };
}

fn hex_run(text: []const u8, from: u32, count: u32) bool {
    if (from + count > text.len) return false;
    for (text[from .. from + count]) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

fn hex_value(digits: []const u8) u21 {
    var code: u21 = 0;
    for (digits) |byte| code = code * 16 + (std.fmt.charToDigit(byte, 16) catch unreachable);
    return code;
}

const REPLACEMENT = "\u{fffd}";

/// The bytes of a string's content (between its quotes) that `string_end` found valid; the
/// text is valid UTF-8.
fn decode_string(arena: std.mem.Allocator, inner: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, inner, '\\') == null) return arena.dupe(u8, inner);
    var out: std.ArrayList(u8) = try .initCapacity(arena, inner.len + 4);
    var at: usize = 0;
    // Each pass moves `at` forward by at least one byte.
    while (at < inner.len) {
        if (inner[at] == '\\') {
            at = try decode_escape(arena, &out, inner, at);
        } else {
            try out.append(arena, inner[at]);
            at += 1;
        }
    }
    return out.items;
}

/// Appends the escape at `inner[at]` (a backslash) and returns the offset after it.
fn decode_escape(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    inner: []const u8,
    at: usize,
) Error!usize {
    assert(inner[at] == '\\' and at + 1 < inner.len);
    const escaped = inner[at + 1];
    const simple: ?u8 = switch (escaped) {
        '"', '\'', '\\', '/' => escaped,
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0b,
        '0' => 0,
        else => null,
    };
    if (simple) |byte| {
        try out.append(arena, byte);
        return at + 2;
    }
    switch (escaped) {
        '\n' => return at + 2,
        '\r' => return if (at + 2 < inner.len and inner[at + 2] == '\n') at + 3 else at + 2,
        'x' => {
            try append_code_point(arena, out, hex_value(inner[at + 2 .. at + 4]));
            return at + 4;
        },
        'u' => {
            var code = hex_value(inner[at + 2 .. at + 6]);
            var end = at + 6;
            if (code >= 0xd800 and code <= 0xdbff and end + 6 <= inner.len and
                inner[end] == '\\' and
                inner[end + 1] == 'u' and hex_run(inner, @intCast(end + 2), 4))
            {
                const low = hex_value(inner[end + 2 .. end + 6]);
                if (low >= 0xdc00 and low <= 0xdfff) {
                    code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                    end += 6;
                }
            }
            try append_code_point(arena, out, code);
            return end;
        },
        else => {
            if (is_line_separator(inner[at + 1 ..])) return at + 4;
            // Any other escaped character stands for itself: drop the backslash.
            return at + 1;
        },
    }
}

/// Appends `code` as UTF-8; a surrogate half is U+FFFD.
fn append_code_point(arena: std.mem.Allocator, out: *std.ArrayList(u8), code: u21) Error!void {
    var buffer: [4]u8 = undefined;
    const width = std.unicode.utf8Encode(code, &buffer) catch |err| switch (err) {
        error.Utf8CannotEncodeSurrogateHalf => return out.appendSlice(arena, REPLACEMENT),
        error.CodepointTooLarge => unreachable,
    };
    try out.appendSlice(arena, buffer[0..width]);
}

/// The offset of the first byte of `text` that does not start a valid UTF-8 sequence; null when
/// the whole text is valid.
fn first_invalid_utf8(text: []const u8) ?u32 {
    if (std.unicode.utf8ValidateSlice(text)) return null;
    var at: u32 = 0;
    // Each pass moves `at` forward by at least one byte.
    while (at < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[at]) catch return at;
        if (at + width > text.len) return at;
        _ = std.unicode.utf8Decode(text[at .. at + width]) catch return at;
        at += width;
    }
    unreachable;
}

/// `Infinity` or `NaN` with an optional sign.
fn special_float(word: []const u8) f64 {
    const negative = word[0] == '-';
    const unsigned = if (word[0] == '+' or word[0] == '-') word[1..] else word;
    const magnitude = if (unsigned[0] == 'I') std.math.inf(f64) else std.math.nan(f64);
    return if (negative) -magnitude else magnitude;
}

/// The value of a number token that `number_token` found valid. A JSON number goes to
/// `std.json.Value.parseFromNumberSlice` as std.json does; a JSON5 decimal first takes its JSON
/// form (no plus sign, a digit on each side of the point).
fn number_value(arena: std.mem.Allocator, token: []const u8) Error!Value {
    const negative = token[0] == '-';
    const plus = token[0] == '+';
    const body = if (negative or plus) token[1..] else token;
    if (body.len >= 2 and body[0] == '0' and (body[1] == 'x' or body[1] == 'X'))
        return hex_integer(body[2..], negative);
    const leading = body[0] == '.';
    const point = std.mem.findScalar(u8, body, '.');
    const trailing = if (point) |at|
        at + 1 == body.len or !std.ascii.isDigit(body[at + 1])
    else
        false;
    var json = token;
    if (plus or leading or trailing) {
        var out: std.ArrayList(u8) = try .initCapacity(arena, body.len + 3);
        if (negative) out.appendAssumeCapacity('-');
        if (leading) out.appendAssumeCapacity('0');
        if (trailing) {
            out.appendSliceAssumeCapacity(body[0 .. point.? + 1]);
            out.appendAssumeCapacity('0');
            out.appendSliceAssumeCapacity(body[point.? + 1 ..]);
        } else out.appendSliceAssumeCapacity(body);
        json = out.items;
    }
    return switch (Value.parseFromNumberSlice(json)) {
        .number_string => |digits| .{ .number_string = try arena.dupe(u8, digits) },
        else => |value| value,
    };
}

fn hex_integer(digits: []const u8, negative: bool) Error!Value {
    const magnitude = std.fmt.parseInt(u64, digits, 16) catch |err| switch (err) {
        error.Overflow => return error.NumberOutOfRange,
        error.InvalidCharacter => unreachable,
    };
    const limit: u64 = if (negative) 1 << 63 else std.math.maxInt(i64);
    if (magnitude > limit) return error.NumberOutOfRange;
    if (negative) return .{ .integer = if (magnitude == 1 << 63)
        std.math.minInt(i64)
    else
        -@as(i64, @intCast(magnitude)) };
    return .{ .integer = @intCast(magnitude) };
}
