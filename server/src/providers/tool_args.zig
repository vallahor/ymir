//! Tool-call arguments as a model streamed them, made into the JSON object text that the
//! history keeps and every request sends (the answer's assembly). A provider refuses a whole
//! request whose history holds a call with broken arguments, so the stored call is always a
//! JSON object: the text as parsed (canonical, sorted keys), after a safe repair, or, when the
//! text cannot be read, an object that holds the raw text under `ARGS_RAW_KEY`. The call does
//! not run then: the model gets `err`. Safe repairs only change how a value is written, never
//! what it holds: a raw control character inside a string (an unescaped newline or tab) and a
//! comma before a closing bracket. Text cut off, an unescaped quote or a missing colon stay
//! errors. A key given twice keeps its last non-empty value (most JSON readers keep the last);
//! when the values differ, `note` says so.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const ARGS_RAW_KEY = "raw_arguments";
/// The deepest nesting of values that the reader and the writer take.
pub const DEPTH_MAX: u32 = 128;
/// Bytes of the text before and after the error position that the error message quotes.
const NEAR_BEFORE: usize = 40;
const NEAR_AFTER: usize = 24;

pub const Check = struct {
    /// A JSON object.
    args: []const u8,
    /// Why the text is not a JSON object; "": it is one, perhaps after a safe repair.
    err: []const u8 = "",
    /// What was decided about the text (keys given twice); "" when nothing.
    note: []const u8 = "",
};

/// Reads tool-call arguments as streamed (see the head of this file). Results in `arena`.
pub fn check(arena: Allocator, text: []const u8) Allocator.Error!Check {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0) return .{ .args = "{}" };
    // The strict reader first (what a reload reads): the whole text one value, no key twice.
    if (std.json.parseFromSliceLeaky(Value, arena, trimmed, .{})) |value| {
        if (value == .object) {
            if (try canonical(arena, value)) |args| return .{ .args = args };
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    var lax: Lax = .{ .arena = arena, .text = trimmed };
    const read: ?Value = lax.value(1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => null,
    };
    if (read) |value| {
        lax.skip_space();
        if (lax.at < trimmed.len) {
            // `fail` records the message and returns the error value; the text below reports it.
            lax.fail("extra text after the arguments' object") catch {};
        } else if (value != .object) {
            lax.message = "the arguments must be one JSON object";
            lax.message_at = 0;
        } else {
            // The reader stops at DEPTH_MAX, the writer's limit too.
            const args = (try canonical(arena, value)) orelse unreachable;
            return .{ .args = args, .note = try dups_note(arena, lax.dups.items) };
        }
    }
    assert(lax.message.len > 0);
    var line: u32 = 1;
    var column: u32 = 1;
    for (trimmed[0..@min(lax.message_at, trimmed.len)]) |c| {
        if (c == '\n') {
            line += 1;
            column = 1;
        } else if (c & 0xC0 != 0x80) column += 1;
    }
    var raw: std.Io.Writer.Allocating = .init(arena);
    write_raw_object(&raw.writer, text) catch return error.OutOfMemory;
    return .{
        .args = raw.written(),
        .err = try arena.print("the arguments are not valid JSON: {s} at line {d}, column {d} " ++
            "(byte {d} of {d}), near {s}; the call did not run", .{
            lax.message,
            line,
            column,
            lax.message_at,
            trimmed.len,
            try quote(arena, near(trimmed, lax.message_at), '"'),
        }),
    };
}

fn write_raw_object(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeAll("{\"" ++ ARGS_RAW_KEY ++ "\":");
    try write_string(w, text);
    try w.writeByte('}');
}

fn dups_note(arena: Allocator, dups: []const []const u8) Allocator.Error![]const u8 {
    if (dups.len == 0) return "";
    var names: std.ArrayList(u8) = .empty;
    for (dups, 0..) |name, index| {
        for (dups[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, name)) break;
        } else {
            if (names.items.len > 0) try names.appendSlice(arena, ", ");
            try names.appendSlice(arena, try quote(arena, name, '"'));
        }
    }
    return arena.print("note: the arguments gave the key {s} more than once with different " ++
        "values; the last non-empty value was used.", .{names.items});
}

/// Up to NEAR_BEFORE bytes of `text` before `at` and NEAR_AFTER after it, cut on rune starts.
fn near(text: []const u8, at: usize) []const u8 {
    var low = at -| NEAR_BEFORE;
    var high = @min(at + NEAR_AFTER, text.len);
    while (low > 0 and low < text.len and text[low] & 0xC0 == 0x80) low -= 1;
    while (high < text.len and text[high] & 0xC0 == 0x80) high += 1;
    return text[low..high];
}

const Lax = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,
    /// The first failure and where it was.
    message: []const u8 = "",
    message_at: usize = 0,
    /// The keys given twice with different values; at most one per key in the text.
    dups: std.ArrayList([]const u8) = .empty,

    const Error = error{ Invalid, OutOfMemory };

    fn fail(lax: *Lax, message: []const u8) error{Invalid} {
        if (lax.message.len == 0) {
            lax.message = message;
            lax.message_at = lax.at;
        }
        return error.Invalid;
    }

    fn ends(lax: *Lax, inside: []const u8) Error {
        return lax.fail(try lax.arena.print(
            "the text ends inside {s} (it may be cut off)",
            .{inside},
        ));
    }

    fn skip_space(lax: *Lax) void {
        while (lax.at < lax.text.len) : (lax.at += 1) {
            switch (lax.text[lax.at]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    fn hex4(lax: *Lax) Error!u21 {
        if (lax.at + 4 > lax.text.len) return lax.ends("a string");
        var rune: u21 = 0;
        for (lax.text[lax.at..][0..4]) |c| {
            const digit = std.fmt.charToDigit(c, 16) catch
                return lax.fail("a \\u escape needs 4 hex digits");
            rune = rune * 16 + digit;
        }
        lax.at += 4;
        return rune;
    }

    fn string(lax: *Lax) Error![]const u8 {
        assert(lax.text[lax.at] == '"');
        lax.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (lax.at < lax.text.len) {
            const c = lax.text[lax.at];
            switch (c) {
                '"' => {
                    lax.at += 1;
                    return out.items;
                },
                '\\' => {
                    if (lax.at + 1 >= lax.text.len) return lax.ends("a string");
                    const escape = lax.text[lax.at + 1];
                    lax.at += 2;
                    switch (escape) {
                        '"', '\\', '/' => try out.append(lax.arena, escape),
                        'b' => try out.append(lax.arena, 0x08),
                        'f' => try out.append(lax.arena, 0x0c),
                        'n' => try out.append(lax.arena, '\n'),
                        'r' => try out.append(lax.arena, '\r'),
                        't' => try out.append(lax.arena, '\t'),
                        'u' => {
                            var rune = try lax.hex4();
                            if (rune >= 0xD800 and rune <= 0xDFFF) {
                                var low: ?u21 = null;
                                if (lax.at + 6 <= lax.text.len and lax.text[lax.at] == '\\' and
                                    lax.text[lax.at + 1] == 'u')
                                {
                                    const save = lax.at;
                                    lax.at += 2;
                                    low = try lax.hex4();
                                    if (surrogate_pair(rune, low) == REPLACEMENT) lax.at = save;
                                }
                                rune = surrogate_pair(rune, low);
                            }
                            var buffer: [4]u8 = undefined;
                            // Not a surrogate: a lone one became the replacement character.
                            const n = std.unicode.utf8Encode(rune, &buffer) catch unreachable;
                            try out.appendSlice(lax.arena, buffer[0..n]);
                        },
                        else => {
                            lax.at -= 2;
                            return lax.fail(try lax.arena.print(
                                "invalid escape \\{u} in a string",
                                .{@as(u21, escape)},
                            ));
                        },
                    }
                },
                else => {
                    // A raw control character: safe to escape, its value is plain.
                    try out.append(lax.arena, c);
                    lax.at += 1;
                },
            }
        }
        return lax.ends("a string");
    }

    fn number(lax: *Lax) Error!Value {
        const start = lax.at;
        if (lax.text[lax.at] == '-') lax.at += 1;
        const digits = lax.at;
        var float = false;
        scan: while (lax.at < lax.text.len) : (lax.at += 1) {
            switch (lax.text[lax.at]) {
                '0'...'9' => {},
                '.', 'e', 'E', '+', '-' => float = true,
                else => break :scan,
            }
        }
        const text = lax.text[start..lax.at];
        if (lax.at == digits) {
            lax.at = start;
            return lax.fail("a number needs digits");
        }
        if (!float) {
            if (std.fmt.parseInt(i64, text, 10)) |n| return .{ .integer = n } else |_| {}
        }
        if (std.fmt.parseFloat(f64, text)) |f| return .{ .float = f } else |_| {}
        lax.at = start;
        return lax.fail(try lax.arena.print("{s} is not a number", .{
            try quote(lax.arena, text, '"'),
        }));
    }

    /// After a string value that ended early: most likely a quote in it that is not escaped.
    fn quote_hint(lax: *const Lax) []const u8 {
        var k = lax.at;
        while (k > 0) : (k -= 1) {
            switch (lax.text[k - 1]) {
                ' ', '\t', '\n', '\r' => {},
                else => break,
            }
        }
        if (k > 0 and lax.text[k - 1] == '"') return " (a \" inside a string must be written \\\")";
        return "";
    }

    /// One value; `depth`: its nesting, 1 for the whole text.
    fn value(lax: *Lax, depth: u32) Error!Value {
        lax.skip_space();
        if (lax.at >= lax.text.len) return lax.fail(
            "the text ends where a value should start (it may be cut off)",
        );
        if (depth > DEPTH_MAX) return lax.fail("values are nested too deep");
        switch (lax.text[lax.at]) {
            '{' => return lax.object(depth),
            '[' => return lax.array(depth),
            '"' => return .{ .string = try lax.string() },
            't', 'f', 'n' => {
                const rest = lax.text[lax.at..];
                const words = [_]struct { []const u8, Value }{
                    .{ "true", .{ .bool = true } },
                    .{ "false", .{ .bool = false } },
                    .{ "null", .null },
                };
                for (words) |word| if (std.mem.startsWith(u8, rest, word[0])) {
                    lax.at += word[0].len;
                    return word[1];
                };
            },
            '-', '0'...'9' => return lax.number(),
            else => {},
        }
        const rest = lax.text[lax.at..];
        const length = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
        const rune: u21 = if (length <= rest.len)
            std.unicode.utf8Decode(rest[0..length]) catch REPLACEMENT
        else
            REPLACEMENT;
        var buffer: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(rune, &buffer) catch unreachable;
        return lax.fail(try lax.arena.print("unexpected {s} where a value should start", .{
            try quote(lax.arena, buffer[0..n], '\''),
        }));
    }

    fn object(lax: *Lax, depth: u32) Error!Value {
        lax.at += 1;
        var map: std.json.ObjectMap = .empty;
        // Each member takes at least one byte of the text.
        for (0..lax.text.len) |_| {
            lax.skip_space();
            if (lax.at >= lax.text.len) return lax.ends("an object");
            if (lax.text[lax.at] == '}') {
                lax.at += 1;
                return .{ .object = map };
            }
            if (lax.text[lax.at] != '"') return lax.fail("expected a quoted key or '}'");
            const key = try lax.string();
            lax.skip_space();
            if (lax.at >= lax.text.len) return lax.ends("an object");
            if (lax.text[lax.at] != ':') return lax.fail(try lax.arena.print(
                "expected ':' after the key {s}",
                .{try quote(lax.arena, key, '"')},
            ));
            lax.at += 1;
            var item = try lax.value(depth + 1);
            const entry = try map.getOrPut(lax.arena, key);
            if (entry.found_existing) {
                const old = entry.value_ptr.*;
                const old_text = (try canonical(lax.arena, old)) orelse unreachable;
                const new_text = (try canonical(lax.arena, item)) orelse unreachable;
                if (!std.mem.eql(u8, old_text, new_text)) try lax.dups.append(lax.arena, key);
                if (empty(item) and !empty(old)) item = old;
            }
            entry.value_ptr.* = item;
            lax.skip_space();
            if (lax.at >= lax.text.len) return lax.ends("an object");
            switch (lax.text[lax.at]) {
                // A comma before '}' is passed over by the '}' case above.
                ',' => lax.at += 1,
                '}' => {},
                else => return lax.fail(try lax.arena.print(
                    "expected ',' or '}}' after a value{s}",
                    .{lax.quote_hint()},
                )),
            }
        }
        return lax.ends("an object");
    }

    fn array(lax: *Lax, depth: u32) Error!Value {
        lax.at += 1;
        var list: std.json.Array = .init(lax.arena);
        // Each item takes at least one byte of the text.
        for (0..lax.text.len) |_| {
            lax.skip_space();
            if (lax.at >= lax.text.len) return lax.ends("an array");
            if (lax.text[lax.at] == ']') {
                lax.at += 1;
                return .{ .array = list };
            }
            try list.append(try lax.value(depth + 1));
            lax.skip_space();
            if (lax.at >= lax.text.len) return lax.ends("an array");
            switch (lax.text[lax.at]) {
                ',' => lax.at += 1,
                ']' => {},
                else => return lax.fail(try lax.arena.print(
                    "expected ',' or ']' after a value{s}",
                    .{lax.quote_hint()},
                )),
            }
        }
        return lax.ends("an array");
    }
};

const REPLACEMENT: u21 = 0xFFFD;

fn surrogate_pair(high: u21, low: ?u21) u21 {
    const second = low orelse return REPLACEMENT;
    if (high < 0xD800 or high >= 0xDC00) return REPLACEMENT;
    if (second < 0xDC00 or second >= 0xE000) return REPLACEMENT;
    return (((high - 0xD800) << 10) | (second - 0xDC00)) + 0x10000;
}

/// An empty value: a key's later empty value does not replace a filled one.
fn empty(item: Value) bool {
    return switch (item) {
        .null => true,
        .string => |text| std.mem.trim(u8, text, " \t\r\n\x0b\x0c").len == 0,
        .array => |list| list.items.len == 0,
        .object => |map| map.count() == 0,
        else => false,
    };
}

// The canonical writer: keys sorted by their bytes, no spaces, strings escaped only where
// JSON needs it or the rune does not print.

const WriteError = error{ WriteFailed, TooDeep, NonFinite };

/// The value as canonical JSON text; null when it is nested deeper than DEPTH_MAX. A number
/// that is not finite gives `{}`, as the whole text cannot be written.
pub fn canonical(arena: Allocator, item: Value) Allocator.Error!?[]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write_value(arena, &out.writer, item, 1) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.TooDeep => return null,
        error.NonFinite => return "{}",
    };
    return out.written();
}

fn write_value(arena: Allocator, w: *std.Io.Writer, item: Value, depth: u32) WriteError!void {
    if (depth > DEPTH_MAX) return error.TooDeep;
    switch (item) {
        .null => try w.writeAll("null"),
        .bool => |flag| try w.writeAll(if (flag) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try write_float(w, f),
        .number_string => |text| {
            const f = std.fmt.parseFloat(f64, text) catch return w.writeAll(text);
            try write_float(w, f);
        },
        .string => |text| try write_string(w, text),
        .array => |list| {
            try w.writeByte('[');
            for (list.items, 0..) |entry, index| {
                if (index > 0) try w.writeByte(',');
                try write_value(arena, w, entry, depth + 1);
            }
            try w.writeByte(']');
        },
        .object => |map| {
            const keys = arena.dupe([]const u8, map.keys()) catch return error.WriteFailed;
            std.mem.sort([]const u8, keys, {}, key_less);
            try w.writeByte('{');
            for (keys, 0..) |key, index| {
                if (index > 0) try w.writeByte(',');
                try write_string(w, key);
                try w.writeByte(':');
                try write_value(arena, w, map.get(key).?, depth + 1);
            }
            try w.writeByte('}');
        },
    }
}

fn key_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The shortest text that reads back as `f`: plain decimals, with an exponent below 1e-6 and
/// from 1e21 on (sign and at least two digits), and ".0" when it would read as an integer.
fn write_float(w: *std.Io.Writer, f: f64) WriteError!void {
    if (!std.math.isFinite(f)) return error.NonFinite;
    const size = @abs(f);
    var buffer: [64]u8 = undefined;
    if (size != 0 and (size < 1e-6 or size >= 1e21)) {
        const text = std.mem.print(&buffer, "{e}", .{f}) catch unreachable;
        const e = std.mem.findScalar(u8, text, 'e').?;
        try w.writeAll(text[0 .. e + 1]);
        var exponent = text[e + 1 ..];
        if (exponent[0] == '-') {
            try w.writeByte('-');
            exponent = exponent[1..];
        } else try w.writeByte('+');
        if (exponent.len < 2) try w.writeByte('0');
        try w.writeAll(exponent);
        return;
    }
    const text = std.mem.print(&buffer, "{d}", .{f}) catch unreachable;
    try w.writeAll(text);
    if (std.mem.findAny(u8, text, ".e") == null) try w.writeAll(".0");
}

const HEX = "0123456789abcdef";

/// A JSON string: `"` and `\` escaped, the control characters as `\b \f \n \r \t` or
/// `\u00xx`, other runes that do not print as `\uxxxx`; a byte that is not UTF-8 as U+FFFD.
pub fn write_string(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var at: usize = 0;
    while (at < text.len) {
        const rune, const width = decode(text[at..]);
        defer at += width;
        if (rune == '"' or rune == '\\') {
            try w.writeByte('\\');
            try w.writeByte(@intCast(rune));
        } else if (printable(rune)) {
            if (rune == REPLACEMENT and width == 1) {
                try w.writeAll("\u{FFFD}");
            } else try w.writeAll(text[at..][0..width]);
        } else if (rune < 0x20) {
            switch (rune) {
                0x08 => try w.writeAll("\\b"),
                0x0c => try w.writeAll("\\f"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                else => try w.print("\\u00{c}{c}", .{ HEX[rune >> 4], HEX[rune & 0xf] }),
            }
        } else if (rune <= 0xFFFF) {
            try write_u16(w, @intCast(rune));
        } else {
            var units: [2]u16 = undefined;
            const offset = rune - 0x10000;
            units[0] = @intCast(0xD800 + (offset >> 10));
            units[1] = @intCast(0xDC00 + (offset & 0x3FF));
            for (units) |unit| try write_u16(w, unit);
        }
    }
    try w.writeByte('"');
}

fn write_u16(w: *std.Io.Writer, unit: u16) std.Io.Writer.Error!void {
    try w.print("\\u{c}{c}{c}{c}", .{
        HEX[unit >> 12],
        HEX[(unit >> 8) & 0xf],
        HEX[(unit >> 4) & 0xf],
        HEX[unit & 0xf],
    });
}

/// The rune at the start of `text` and its byte count; a byte that does not start a whole
/// UTF-8 rune is U+FFFD with width 1.
fn decode(text: []const u8) struct { u21, usize } {
    assert(text.len > 0);
    if (text[0] < 0x80) return .{ text[0], 1 };
    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return .{ REPLACEMENT, 1 };
    if (length > text.len) return .{ REPLACEMENT, 1 };
    const rune = std.unicode.utf8Decode(text[0..length]) catch return .{ REPLACEMENT, 1 };
    return .{ rune, length };
}

/// The runes of the Unicode classes L, M, N, P and S and the space print as they are. This
/// list holds the runes outside them that model text meets: controls, the other spaces, line
/// and paragraph separators, format characters, private use and noncharacters. An unassigned
/// rune counts as printable.
fn printable(rune: u21) bool {
    if (rune < 0x80) return rune >= 0x20 and rune < 0x7f;
    return switch (rune) {
        0x80...0xA0, 0xAD, 0x600...0x605, 0x61C, 0x6DD, 0x70F, 0x180E, 0x1680 => false,
        0x2000...0x200F, 0x2028...0x202F, 0x205F...0x206F, 0x3000 => false,
        0xD800...0xF8FF, 0xFEFF, 0xFFF9...0xFFFB, 0xFFFE, 0xFFFF => false,
        0x110BD, 0x110CD, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A => false,
        0xE0000...0xE007F, 0xF0000...0x10FFFF => false,
        else => true,
    };
}

/// `text` quoted as the error messages show it: `quote_char` around it; the quote and `\`
/// escaped; `\a \b \e \f \n \r \t \v`; other controls as `\xNN`; other runes that do not print
/// as `\uNNNN` or `\UNNNNNNNN`; a byte that is not UTF-8 as `\xNN`.
fn quote(arena: Allocator, text: []const u8, quote_char: u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, quote_char);
    var at: usize = 0;
    while (at < text.len) {
        const rune, const width = decode(text[at..]);
        defer at += width;
        if (rune == REPLACEMENT and width == 1) {
            try out.print(arena, "\\x{c}{c}", .{ HEX[text[at] >> 4], HEX[text[at] & 0xf] });
        } else if (rune == '\\' or rune == quote_char) {
            try out.append(arena, '\\');
            try out.append(arena, @intCast(rune));
        } else if (printable(rune)) {
            try out.appendSlice(arena, text[at..][0..width]);
        } else switch (rune) {
            0x07 => try out.appendSlice(arena, "\\a"),
            0x08 => try out.appendSlice(arena, "\\b"),
            0x1b => try out.appendSlice(arena, "\\e"),
            0x0c => try out.appendSlice(arena, "\\f"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0x0b => try out.appendSlice(arena, "\\v"),
            else => if (rune < 0x20 or rune == 0x7f) {
                try out.print(arena, "\\x{c}{c}", .{ HEX[rune >> 4], HEX[rune & 0xf] });
            } else if (rune < 0x10000) {
                try out.print(arena, "\\u{x:0>4}", .{rune});
            } else try out.print(arena, "\\U{x:0>8}", .{rune}),
        }
    }
    try out.append(arena, quote_char);
    return out.items;
}

// Tests: the arguments as models sent them in recorded failures.

const testing = std.testing;

const BAD_CUT = "{\"path\":\"sphinx/domains/cpp.py\",\"oldText\":\"    def _parse_literal(self):" ++
    "\\n        # -> integer-lit";
const BAD_COLON = "{\"path\":\"a.py\",\"newText\"}";
const BAD_QUOTE = "{\"command\":\"echo \"hi\"\"}";
const RAW_NEWLINE = "{\"command\":\"ls\n\twc -l\"}";
const TRAILING = "{\"path\":\"a.txt\",\"limit\":3,}";
const DUP_CODE = "{\"code\":\"text(1)\",\"language\":\"lua\",\"code\":\"text(2)\"}";

fn raw_of(arena: Allocator, args: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, args, .{});
    if (parsed != .object) return error.NotAnObject;
    const raw = parsed.object.get(ARGS_RAW_KEY) orelse return error.NoRawKey;
    if (raw != .string) return error.NotAString;
    return raw.string;
}

test "tool_args: text that cannot be read is kept under raw_arguments with its error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad = [_][]const u8{
        BAD_CUT,
        BAD_COLON,
        BAD_QUOTE,
        "[1,2]",
        "{\"a\":1}{\"b\":2}",
        "{\"a\":\"x\\q",
    };
    for (bad) |text| {
        const c = try check(arena, text);
        try testing.expectEqualStrings(text, try raw_of(arena, c.args));
        try testing.expect(std.mem.startsWith(u8, c.err, "the arguments are not valid JSON: "));
        try testing.expect(std.mem.find(u8, c.err, "line 1, column ") != null);
    }
    try testing.expectEqualStrings("the arguments are not valid JSON: the text ends inside a " ++
        "string (it may be cut off) at line 1, column 99 (byte 98 of 98), near \"" ++
        "literal(self):\\\\n        # -> integer-lit\"; the call did not run", (try check(
        arena,
        BAD_CUT,
    )).err);
    try testing.expectEqualStrings("the arguments are not valid JSON: expected ',' or '}' " ++
        "after a value (a \" inside a string must be written \\\") at line 1, column 19 " ++
        "(byte 18 of 23), near \"{\\\"command\\\":\\\"echo \\\"hi\\\"\\\"}\"; the call did not run", (try check(arena, BAD_QUOTE)).err);
    try testing.expectEqualStrings("the arguments are not valid JSON: expected ':' after the " ++
        "key \"newText\" at line 1, column 25 (byte 24 of 25), near " ++
        "\"{\\\"path\\\":\\\"a.py\\\"," ++
        "\\\"newText\\\"}\"; the call did not run", (try check(arena, BAD_COLON)).err);
    try testing.expectEqualStrings("the arguments are not valid JSON: the arguments must be " ++
        "one JSON object at line 1, column 1 (byte 0 of 5), near \"[1,2]\"; the call did not run", (try check(arena, "[1,2]")).err);
    try testing.expectEqualStrings("the arguments are not valid JSON: extra text after the " ++
        "arguments' object at line 1, column 8 (byte 7 of 14), near " ++
        "\"{\\\"a\\\":1}{\\\"b\\\":2}\";" ++
        " the call did not run", (try check(arena, "{\"a\":1}{\"b\":2}")).err);
    try testing.expectEqualStrings("the arguments are not valid JSON: invalid escape \\q in a " ++
        "string at line 1, column 8 (byte 7 of 9), near \"{\\\"a\\\":\\\"x\\\\q\"; the call did " ++
        "not run", (try check(arena, "{\"a\":\"x\\q")).err);
}

test "tool_args: a raw control character and a trailing comma are safe repairs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const newline = try check(arena, RAW_NEWLINE);
    try testing.expectEqualStrings("", newline.err);
    try testing.expectEqualStrings("{\"command\":\"ls\\n\\twc -l\"}", newline.args);
    const trailing = try check(arena, TRAILING);
    try testing.expectEqualStrings("", trailing.err);
    try testing.expectEqualStrings("{\"limit\":3,\"path\":\"a.txt\"}", trailing.args);
}

test "tool_args: a key given twice keeps its last non-empty value, and the note names it once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const code = try check(arena, DUP_CODE);
    try testing.expectEqualStrings("{\"code\":\"text(2)\",\"language\":\"lua\"}", code.args);
    try testing.expectEqualStrings("note: the arguments gave the key \"code\" more than once " ++
        "with different values; the last non-empty value was used.", code.note);
    const kept = try check(arena, "{\"code\":\"text(1)\",\"code\":\"\"}");
    try testing.expectEqualStrings("{\"code\":\"text(1)\"}", kept.args);
    try testing.expect(kept.note.len > 0);
    const same = try check(arena, "{\"path\":\"a\",\"path\":\"a\"}");
    try testing.expectEqualStrings("{\"path\":\"a\"}", same.args);
    try testing.expectEqualStrings("", same.note);
}

test "tool_args: valid text is written with sorted keys, the streamed order dropped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "{\"newText\":\"delta\",\"oldText\":\"bravo\",\"path\":\"src/notes.txt\"}",
        (try check(
            arena,
            "{\"path\":\"src/notes.txt\",\"oldText\":\"bravo\",\"newText\":\"delta\"}",
        )).args,
    );
    try testing.expectEqualStrings(
        "{\"a\":\"\u{e9}\u{1F600}\",\"b\":1}",
        (try check(arena, " {\"b\":1,\"a\":\"\\u00e9\\ud83d\\ude00\"} ")).args,
    );
    try testing.expectEqualStrings("{}", (try check(arena, "")).args);
    try testing.expectEqualStrings(
        "{\"f\":[1.5,100.0,1e+21,1.5e-07,0.000001,-0.0],\"o\":{\"x\":true,\"y\":null}}",
        (try check(
            arena,
            "{\"o\":{\"y\":null,\"x\":true},\"f\":[1.5,100.0,1e21,1.5e-7,1e-6,-0.0]}",
        )).args,
    );
    try testing.expectEqualStrings(
        "{\"s\":\"\\u0001\\u007f\\u00a0/<>\"}",
        (try check(arena, "{\"s\":\"\\u0001\\u007f\\u00a0\\/<>\"}")).args,
    );
}
