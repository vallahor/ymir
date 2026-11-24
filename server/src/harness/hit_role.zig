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
    if (decl_name(text)) |name| {
        if (names_word(name, word)) return .def;
    }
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

const SPACE = " \t\r\n\x0b\x0c";

/// The verdict of one declaration rule: the declared name, or no declaration at all.
const Decl = union(enum) { name: []const u8, none };

/// The name that `line` declares, read from its text alone: the definition of a match on a line
/// no finder reads as a definition, such as a C prototype with no body. Null: no declaration.
fn decl_name(line: []const u8) ?[]const u8 {
    const t = skip_attributes(std.mem.trim(u8, line, SPACE)) orelse return null;
    if (t.len == 0 or t[0] == '}' or t[0] == ')' or t[0] == '@') return null;
    if (t[0] == '#' and !std.mem.startsWith(u8, t, "#force")) return null;
    for ([_][]const u8{ "//", "/*", "*", "--" }) |prefix| {
        if (std.mem.startsWith(u8, t, prefix)) return null;
    }
    const found = constant_decl(line, t) orelse keyword_decl(t) orelse script_decl(t) orelse
        c_like_decl(t) orelse return null;
    const name = switch (found) {
        .name => |name| name,
        .none => return null,
    };
    if (!std.unicode.utf8ValidateSlice(name)) return null;
    return name;
}

/// Skips the attributes and decorators before a declaration on the same line: `@(private)`,
/// `@Override`. Null: an `@` with no name.
fn skip_attributes(text: []const u8) ?[]const u8 {
    var t = text;
    while (t.len > 1 and t[0] == '@') {
        var end: usize = 1;
        while (end < t.len and (is_word_byte(t[end]) or t[end] == '.')) end += 1;
        if (end < t.len and t[end] == '(') {
            var depth: u32 = 0;
            while (end < t.len) : (end += 1) {
                if (t[end] == '(') depth += 1;
                if (t[end] == ')') {
                    depth -= 1;
                    if (depth == 0) {
                        end += 1;
                        break;
                    }
                }
            }
        }
        if (end == 1) return null;
        t = std.mem.trimStart(u8, t[end..], SPACE);
    }
    return t;
}

/// `name :: proc`, a constant or a type; a global with a body, `NAME := T{` or `NAME: T = {`
/// (column 0 only: indented, it is a local). `t`: `line` trimmed.
fn constant_decl(line: []const u8, t: []const u8) ?Decl {
    if (std.mem.find(u8, t, "::")) |at| {
        const head = std.mem.trim(u8, t[0..at], SPACE);
        if (at > 0 and is_ident(head)) return .{ .name = head };
    }
    if (line[0] == ' ' or line[0] == '\t' or !std.mem.endsWith(u8, t, "{")) return null;
    const colon = std.mem.findScalar(u8, t, ':') orelse return null;
    const head = std.mem.trim(u8, t[0..colon], SPACE);
    if (colon == 0 or !is_ident(head)) return null;
    const offset = std.mem.findScalar(u8, t[colon + 1 ..], '=') orelse return null;
    const equals = colon + 1 + offset;
    if (equals + 1 >= t.len or (t[equals + 1] != '=' and t[equals + 1] != '>')) {
        return .{ .name = head };
    }
    return null;
}

const MODIFIERS = [_][]const u8{
    "export ", "default ", "pub ",    "pub(crate) ", "async ",    "static ",
    "local ",  "private ", "public ", "protected ",  "abstract ", "final ",
    "unsafe ", "inline ",  "extern ", "override ",   "virtual ",
};

const KEYWORDS = [_][]const u8{
    "func",  "def",  "fn",        "function", "class",  "struct", "enum", "union",
    "trait", "impl", "interface", "type",     "module", "proc",   "sub",
};

/// `t` without the modifiers before a declaration's keyword: `pub`, `export`, `static`...
fn strip_modifiers(t: []const u8) []const u8 {
    var w = t;
    var changed = true;
    while (changed) {
        changed = false;
        for (MODIFIERS) |modifier| {
            if (!std.mem.startsWith(u8, w, modifier)) continue;
            w = std.mem.trimStart(u8, w[modifier.len..], SPACE);
            changed = true;
        }
    }
    return w;
}

/// A keyword declaration: `fn name`, `def name`, `class Name`, a Go method `func (r *T) Name`,
/// `impl<T> Trait for Name`. A matching keyword decides.
fn keyword_decl(t: []const u8) ?Decl {
    const w = strip_modifiers(t);
    for (KEYWORDS) |keyword| {
        if (!std.mem.startsWith(u8, w, keyword) or w.len == keyword.len) continue;
        const next = w[keyword.len];
        if (next != ' ' and next != '\t' and next != '(' and next != '<') continue;
        var rest = std.mem.trimStart(u8, w[keyword.len..], SPACE);
        if (std.mem.eql(u8, keyword, "func") and std.mem.startsWith(u8, rest, "(")) {
            const close = std.mem.findScalar(u8, rest, ')') orelse return .none;
            rest = std.mem.trimStart(u8, rest[close + 1 ..], SPACE);
        }
        if (std.mem.eql(u8, keyword, "impl")) {
            if (std.mem.startsWith(u8, rest, "<")) {
                const close = std.mem.findScalar(u8, rest, '>') orelse 0;
                rest = std.mem.trimStart(u8, rest[close + 1 ..], SPACE);
            }
            if (std.mem.find(u8, rest, " for ")) |at| {
                rest = std.mem.trimStart(u8, rest[at + " for ".len ..], SPACE);
            }
        }
        const name = ident_prefix(rest);
        if (name.len == 0) return .none;
        if (std.mem.eql(u8, keyword, "type") and std.mem.findScalar(u8, t, '{') == null and
            std.mem.find(u8, t, "struct") == null and std.mem.find(u8, t, "interface") == null and
            std.mem.findScalar(u8, t, '=') == null) return .none;
        return .{ .name = name };
    }
    return null;
}

/// JavaScript `const name = (...) =>` or `= function`; Lua and JavaScript `name = function(`.
fn script_decl(t: []const u8) ?Decl {
    const w = strip_modifiers(t);
    for ([_][]const u8{ "const ", "let ", "var " }) |binding| {
        if (!std.mem.startsWith(u8, w, binding)) continue;
        const rest = std.mem.trimStart(u8, w[binding.len..], SPACE);
        const name = ident_prefix(rest);
        const after = std.mem.trimStart(u8, rest[name.len..], SPACE);
        if (name.len > 0 and std.mem.startsWith(u8, after, "=") and
            (std.mem.find(u8, after, "=>") != null or std.mem.find(u8, after, "function") != null))
            return .{ .name = name };
        return .none;
    }
    const equals = std.mem.find(u8, w, "= function") orelse return null;
    if (equals == 0) return null;
    const head = w[0..equals];
    const local = if (std.mem.startsWith(u8, head, "local ")) head["local ".len..] else head;
    const left = std.mem.trim(u8, local, SPACE);
    if (is_dotted(left)) return .{ .name = left };
    return null;
}

const STATEMENTS = [_][]const u8{
    "if",    "for",  "while", "switch",  "return", "else", "elif",  "with",
    "match", "case", "when",  "foreach", "defer",  "try",  "catch", "do",
};

const NOT_NAMES = [_][]const u8{
    "if",    "for",   "while",  "switch", "catch", "return",  "else",   "do",
    "case",  "when",  "elif",   "with",   "match", "foreach", "sizeof", "assert",
    "defer", "print", "printf", "await",  "throw", "new",     "delete", "not",
    "and",   "or",    "in",
};

/// C-like: `[type words] name(args) {` or `... name(args)`: a line with `(` whose head is not a
/// keyword and has no `=` or `;`.
fn c_like_decl(t: []const u8) ?Decl {
    const w = strip_modifiers(t);
    const open = std.mem.findScalar(u8, w, '(') orelse return .none;
    if (open == 0 or std.mem.findScalar(u8, w, ';') != null) return .none;
    if (std.mem.findScalar(u8, w[0..open], '=') != null) return .none;
    const body = std.mem.endsWith(u8, w, "{");
    if (!body and !std.mem.endsWith(u8, w, ")")) return .none;
    // A call that takes a callback, `it("...", () => {)`, is not a declaration.
    const args = std.mem.trimStart(u8, w[open + 1 ..], SPACE);
    if (args.len > 0 and (args[0] == '"' or args[0] == '\'' or args[0] == '`')) return .none;
    for ([_][]const u8{ "=>", "function(", "function (" }) |callback| {
        if (std.mem.find(u8, w[open..], callback) != null) return .none;
    }
    const first_word = w[0 .. std.mem.findAny(u8, w, " (\t") orelse 0];
    for (STATEMENTS) |statement| {
        if (std.mem.eql(u8, first_word, statement)) return .none;
    }
    const head = std.mem.trimEnd(u8, w[0..open], SPACE);
    var start = head.len;
    while (start > 0 and is_word_byte(head[start - 1])) start -= 1;
    const name = head[start..];
    if (name.len == 0 or std.ascii.isDigit(name[0])) return .none;
    for (NOT_NAMES) |word| {
        if (std.mem.eql(u8, name, word)) return .none;
    }
    // A call on its own line is not a declaration.
    if (start == 0 and !body) return .none;
    if (start > 0) {
        const before = std.mem.trimEnd(u8, head[0..start], SPACE);
        if (before.len == 0) return .none;
        for ([_][]const u8{ ".", "->", ",", "(" }) |suffix| {
            if (std.mem.endsWith(u8, before, suffix)) return .none;
        }
        for ([_][]const u8{ "return", "else", "await", "new", "throw", "case", "yield" }) |word| {
            if (std.mem.endsWith(u8, before, word)) return .none;
        }
    }
    return .{ .name = name };
}

fn is_ident(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!is_word_byte(byte)) return false;
    return true;
}

/// A name or a dotted path of names: `M.run`, `self.x`.
fn is_dotted(text: []const u8) bool {
    if (text.len == 0 or text[0] == '.' or text[text.len - 1] == '.') return false;
    for (text) |byte| if (!is_word_byte(byte) and byte != '.') return false;
    return true;
}

/// The name at the start of `text`, dotted (`a.b`) or qualified (`a::b`).
fn ident_prefix(text: []const u8) []const u8 {
    var end: usize = 0;
    while (end < text.len) : (end += 1) {
        const byte = text[end];
        if (is_word_byte(byte) or byte == '.') continue;
        const qualified = byte == ':' and end > 0 and end + 1 < text.len;
        if (qualified and is_word_byte(text[end + 1])) continue;
        break;
    }
    return std.mem.trimEnd(u8, text[0..end], ".:");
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

test "hit role: a line that declares the word is a definition with no finder entry" {
    const none = [_]Entry{};
    // A C prototype with no body and no `;`: the finder has no entry for it.
    try testing.expectEqual(Role.def, of("src/a.c", "int main(void)", 4, &none, "", 2));
    try testing.expectEqual(Role.def, of("a.c", "static int helper(int a) {", 11, &none, "", 1));
    try testing.expectEqual(Role.def, of("a.zig", "pub fn main() void {", 7, &none, "", 1));
    try testing.expectEqual(Role.def, of("a.odin", "main :: proc() {", 0, &none, "", 1));
    try testing.expectEqual(Role.def, of("a.js", "const run = () => {", 6, &none, "", 1));
    try testing.expectEqual(Role.def, of("a.lua", "run = function(x)", 0, &none, "", 1));
    const java = "@Override public void main() {";
    try testing.expectEqual(Role.def, of("A.java", java, 22, &none, "", 1));
    try testing.expectEqual(Role.def, of("a.go", "func (s *S) main() {", 12, &none, "", 1));
    // A `;`, a statement keyword or a call word before the name: no declaration.
    try testing.expectEqual(Role.call, of("a.c", "int main(void);", 4, &none, "", 1));
    try testing.expectEqual(Role.call, of("a.c", "    return main(x)", 11, &none, "", 3));
    try testing.expectEqual(Role.call, of("a.c", "if (main(x)) {", 4, &none, "", 3));
    try testing.expectEqual(Role.call, of("a.c", "int x = main(1);", 8, &none, "", 3));
    // A body with a `;` on the line: the text alone does not read it as a declaration.
    const inline_body = "int other(void) { return main(); }";
    try testing.expectEqual(Role.call, of("a.c", inline_body, 25, &none, "", 1));
}
