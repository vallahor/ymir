//! The role of a grep match on its line: a definition, a call, a use, a comment, a string or a
//! test. It is read from the line's text and the file's definitions, without a language server,
//! so it is a good guess, not an exact answer.

const std = @import("std");
const read_defs = @import("read_defs.zig");
const Entry = read_defs.Entry;

pub const Role = enum { def, call, ref, comment, string, @"test" };

/// The role of the match at byte `column` (from 0) of `text`, line `line` of the file shown as
/// `path`. `entries`: the file's definitions; `enclosing`: the name of the innermost one that
/// holds the line ("" when none).
pub fn of(
    path: []const u8,
    text: []const u8,
    column: usize,
    entries: []const Entry,
    enclosing: []const u8,
    line: u32,
) Role {
    const at = @min(column, text.len);
    if (comment_at(text, at)) return .comment;
    if (string_at(text, at)) return .string;
    const word = word_at(text, at);
    for (entries) |entry| {
        if (entry.first == line and names_word(entry.name, word)) return .def;
    }
    if (is_test(path, enclosing)) return .@"test";
    if (word.len > 0) {
        const rest = std.mem.trimStart(u8, text[@min(at + word.len, text.len)..], " \t\r\n");
        if (std.mem.startsWith(u8, rest, "(")) return .call;
        if (std.mem.startsWith(u8, rest, "{") and std.ascii.isUpper(word[0])) return .call;
    }
    return .ref;
}

/// A definition named `name` is the one the match names: no word, the same word, or a word that
/// holds the name (a qualified call) when the name is longer than 2 bytes.
fn names_word(name: []const u8, word: []const u8) bool {
    if (word.len == 0 or std.mem.eql(u8, name, word)) return true;
    return name.len > 2 and std.mem.find(u8, word, name) != null;
}

/// A test file by its name, or a test definition by its name.
fn is_test(path: []const u8, symbol: []const u8) bool {
    const slash = std.mem.findScalarLast(u8, path, '/');
    const base = if (slash) |at| path[at + 1 ..] else path;
    if (std.mem.find(u8, base, "_test.") != null or std.mem.startsWith(u8, base, "test_"))
        return true;
    if (std.mem.find(u8, base, ".test.") != null or std.mem.find(u8, base, ".spec.") != null)
        return true;
    if (std.mem.find(u8, path, "/tests/") != null or std.mem.find(u8, path, "/test/") != null)
        return true;
    return std.mem.startsWith(u8, symbol, "test") or std.mem.startsWith(u8, symbol, "Test");
}

fn is_word_byte(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphanumeric(byte) or byte >= 0x80;
}

/// The identifier around byte `at` of `text`; "" when none.
fn word_at(text: []const u8, at: usize) []const u8 {
    if (at >= text.len) return "";
    var start = at;
    while (start > 0 and is_word_byte(text[start - 1])) start -= 1;
    var end = at;
    while (end < text.len and is_word_byte(text[end])) end += 1;
    return text[start..end];
}

/// Byte `at` is in a comment: the line starts like one, or a `//` or ` #` comes before it outside
/// a quote.
fn comment_at(text: []const u8, at: usize) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "*") or std.mem.startsWith(u8, trimmed, "/*") or
        std.mem.startsWith(u8, trimmed, "--")) return true;
    if (std.mem.startsWith(u8, trimmed, "#")) {
        for ([_][]const u8{ "#include", "#define", "#if" }) |directive| {
            if (std.mem.startsWith(u8, trimmed, directive)) break;
        } else return true;
    }
    var quote: u8 = 0;
    for (text[0..at], 0..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;
            continue;
        }
        switch (byte) {
            '"', '\'', '`' => quote = byte,
            '/' => if (index + 1 < text.len and text[index + 1] == '/') return true,
            '#' => if (index > 0 and (text[index - 1] == ' ' or text[index - 1] == '\t'))
                return true,
            else => {},
        }
    }
    return false;
}

/// Byte `at` is inside a quoted string; a `'` after a word byte is not a quote (a Rust lifetime,
/// an English word).
fn string_at(text: []const u8, at: usize) bool {
    var quote: u8 = 0;
    var index: usize = 0;
    while (index < at) : (index += 1) {
        const byte = text[index];
        if (quote != 0) {
            if (byte == '\\') {
                index += 1;
            } else if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '`' or (byte == '\'' and (index == 0 or
            !is_word_byte(text[index - 1])))) quote = byte;
    }
    return quote != 0;
}

const testing = std.testing;

test "hit role: comments, strings, definitions, tests, calls and uses" {
    const defs = [_]Entry{
        .{
            .path = "",
            .name = "parse_args",
            .parent = "",
            .kind = .function,
            .first = 4,
            .last = 12,
            .depth = 0,
        },
        .{
            .path = "",
            .name = "main",
            .parent = "",
            .kind = .function,
            .first = 14,
            .last = 16,
            .depth = 0,
        },
    };
    try testing.expectEqual(
        Role.comment,
        of("a.go", "// parse_args reads the flags.", 3, &defs, "", 3),
    );
    try testing.expectEqual(Role.comment, of("a.py", "x = 1  # parse_args", 9, &defs, "", 2));
    try testing.expectEqual(Role.ref, of("a.c", "#include \"parse_args.h\"", 0, &defs, "", 1));
    try testing.expectEqual(Role.string, of("a.go", "s := \"parse_args\"", 6, &defs, "main", 15));
    try testing.expectEqual(
        Role.def,
        of("a.go", "func parse_args(argv []string) int {", 5, &defs, "parse_args", 4),
    );
    try testing.expectEqual(Role.call, of("a.go", "\t_ = parse_args(nil)", 5, &defs, "main", 15));
    try testing.expectEqual(Role.call, of("a.go", "p := Point{1, 2}", 5, &defs, "main", 15));
    try testing.expectEqual(Role.ref, of("a.go", "f := parse_args", 5, &defs, "main", 15));
    try testing.expectEqual(Role.@"test", of("a_test.go", "\tparse_args(nil)", 1, &defs, "", 20));
    try testing.expectEqual(
        Role.@"test",
        of("a.go", "\tparse_args(nil)", 1, &defs, "TestParse", 20),
    );
    try testing.expectEqual(
        Role.ref,
        of("docs/notes.md", "TODO: more flags", 0, &defs, "Notes", 4),
    );
}
