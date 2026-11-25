//! Where a line of source sits without a language server: the declaration that starts on a line,
//! the last line of a declaration, and the innermost declaration around a line. Line-based: a
//! declaration is a line that starts like one in the common languages (`name :: proc`, `func`,
//! `def`, `fn`, `function`, `class`, `struct`, C-like `type name(args) {`). Its end is the closing
//! brace, or for a line that ends in ":" the last line indented more. git{blame={symbol=}} uses it
//! to turn a name into a range of lines.

const std = @import("std");
const assert = std.debug.assert;

/// How far `enclosing` looks up and how far a range is followed down, in lines.
pub const SCAN_MAX = 4000;
/// How far a header over several lines is followed to the line that opens its body.
const HEADER_LINES_MAX = 40;
/// The bytes of a file that `enclosing` looks at for a NUL (a binary file).
const BINARY_SCAN_BYTES = 8 << 10;
/// The indent of a blank line: more than any real indent.
const BLANK_INDENT: i64 = 1 << 30;

pub const Kind = enum {
    proc,
    @"struct",
    @"enum",
    @"union",
    type,
    @"const",
    @"var",
    function,
    method,
    class,
    impl,
    module,
};

pub const Decl = struct { name: []const u8, kind: Kind };

/// A declaration with its 1-based first and last lines.
pub const Range = struct { decl: Decl, first: usize, last: usize };

const SPACE = " \t\r\n\x0b\x0c";

/// The declaration that starts on `line`, if `line` starts like one. A name that is not UTF-8
/// (a binary file) is none.
pub fn decl_at(line: []const u8) ?Decl {
    const decl = decl_raw(line) orelse return null;
    if (!std.unicode.utf8ValidateSlice(decl.name)) return null;
    return decl;
}

const Key = struct { word: []const u8, kind: Kind };
const KEYS = [_]Key{
    .{ .word = "func", .kind = .function },  .{ .word = "def", .kind = .function },
    .{ .word = "fn", .kind = .function },    .{ .word = "function", .kind = .function },
    .{ .word = "class", .kind = .class },    .{ .word = "struct", .kind = .@"struct" },
    .{ .word = "enum", .kind = .@"enum" },   .{ .word = "union", .kind = .@"union" },
    .{ .word = "trait", .kind = .type },     .{ .word = "impl", .kind = .impl },
    .{ .word = "interface", .kind = .type }, .{ .word = "type", .kind = .type },
    .{ .word = "module", .kind = .module },  .{ .word = "proc", .kind = .proc },
    .{ .word = "sub", .kind = .function },
};
const MODIFIERS = [_][]const u8{
    "export ", "default ", "pub ",    "pub(crate) ", "async ",    "static ",
    "local ",  "private ", "public ", "protected ",  "abstract ", "final ",
    "unsafe ", "inline ",  "extern ", "override ",   "virtual ",
};
const TYPE_KINDS = [_]struct { []const u8, Kind }{
    .{ "proc", .proc },      .{ "struct", .@"struct" }, .{ "enum", .@"enum" },
    .{ "union", .@"union" }, .{ "distinct", .type },    .{ "bit_set", .type },
    .{ "bit_field", .type },
};
const HEAD_KEYWORDS = [_][]const u8{
    "if",    "for",  "while", "switch",  "return", "else", "elif",  "with",
    "match", "case", "when",  "foreach", "defer",  "try",  "catch", "do",
};
const NAME_KEYWORDS = [_][]const u8{
    "if",     "for",   "while", "switch", "catch",   "return", "else",   "do",    "case",
    "when",   "elif",  "with",  "match",  "foreach", "sizeof", "assert", "defer", "print",
    "printf", "await", "throw", "new",    "delete",  "not",    "and",    "or",    "in",
};
const BEFORE_KEYWORDS = [_][]const u8{ "return", "else", "await", "new", "throw", "case", "yield" };

fn decl_raw(line: []const u8) ?Decl {
    var t = std.mem.trim(u8, line, SPACE);
    // Attributes and decorators before a declaration on the same line: each loop takes at least
    // two bytes of t.
    while (t.len > 1 and t[0] == '@') {
        var j: usize = 1;
        while (j < t.len and (is_ident_byte(t[j]) or t[j] == '.')) j += 1;
        if (j < t.len and t[j] == '(') {
            var depth: u32 = 0;
            while (j < t.len) : (j += 1) {
                if (t[j] == '(') depth += 1;
                if (t[j] == ')') {
                    depth -|= 1;
                    if (depth == 0) {
                        j += 1;
                        break;
                    }
                }
            }
        }
        if (j == 1) return null;
        t = std.mem.trimStart(u8, t[j..], SPACE);
    }
    if (t.len == 0 or t[0] == '}' or t[0] == ')' or t[0] == '@') return null;
    if (t[0] == '#' and !std.mem.startsWith(u8, t, "#force")) return null;
    for ([_][]const u8{ "//", "/*", "*", "--" }) |comment| {
        if (std.mem.startsWith(u8, t, comment)) return null;
    }
    if (std.mem.find(u8, t, "::")) |i| {
        const name = std.mem.trim(u8, t[0..i], SPACE);
        if (i > 0 and is_ident(name)) {
            var rest = std.mem.trim(u8, t[i + 2 ..], SPACE);
            // Each loop takes at least one byte of rest.
            while (std.mem.startsWith(u8, rest, "#")) {
                const space = std.mem.findScalar(u8, rest, ' ') orelse break;
                rest = std.mem.trimStart(u8, rest[space..], SPACE);
            }
            var kind: Kind = .@"const";
            for (TYPE_KINDS) |entry| {
                if (std.mem.startsWith(u8, rest, entry[0])) {
                    kind = entry[1];
                    break;
                }
            }
            return .{ .name = name, .kind = kind };
        }
    }
    // A global with a body, `NAME := T{` or `NAME: T = {`; indented, it is a local.
    if (line[0] != ' ' and line[0] != '\t' and std.mem.endsWith(u8, t, "{")) {
        if (std.mem.findScalar(u8, t, ':')) |i| {
            const name = std.mem.trim(u8, t[0..i], SPACE);
            if (i > 0 and is_ident(name)) {
                if (std.mem.findScalar(u8, t[i + 1 ..], '=')) |offset| {
                    const eq = i + 1 + offset;
                    if (eq + 1 >= t.len or (t[eq + 1] != '=' and t[eq + 1] != '>')) {
                        return .{ .name = name, .kind = .@"var" };
                    }
                }
            }
        }
    }
    var w = t;
    // Each loop takes a modifier off w or ends.
    while (true) {
        var changed = false;
        for (MODIFIERS) |modifier| {
            if (std.mem.startsWith(u8, w, modifier)) {
                w = std.mem.trimStart(u8, w[modifier.len..], SPACE);
                changed = true;
            }
        }
        if (!changed) break;
    }
    for (KEYS) |key| {
        if (!std.mem.startsWith(u8, w, key.word) or w.len == key.word.len) continue;
        const after = w[key.word.len];
        if (after != ' ' and after != '\t' and after != '(' and after != '<') continue;
        var rest = std.mem.trimStart(u8, w[key.word.len..], SPACE);
        var kind = key.kind;
        if (std.mem.eql(u8, key.word, "func") and std.mem.startsWith(u8, rest, "(")) {
            // A Go method: func (r *T) Name(
            const close = std.mem.findScalar(u8, rest, ')') orelse return null;
            rest = std.mem.trimStart(u8, rest[close + 1 ..], SPACE);
            kind = .method;
        }
        if (std.mem.eql(u8, key.word, "impl")) {
            if (std.mem.startsWith(u8, rest, "<")) {
                const close = std.mem.findScalar(u8, rest, '>') orelse 0;
                rest = std.mem.trimStart(u8, rest[close + 1 ..], SPACE);
            }
            if (std.mem.find(u8, rest, " for ")) |f| {
                rest = std.mem.trimStart(u8, rest[f + 5 ..], SPACE);
            }
        }
        const name = ident_prefix(rest);
        if (name.len == 0) return null;
        if (std.mem.eql(u8, key.word, "type") and !contains(t, "{") and
            !contains(t, "struct") and !contains(t, "interface") and !contains(t, "="))
        {
            return null;
        }
        return .{ .name = name, .kind = kind };
    }
    for ([_][]const u8{ "const ", "let ", "var " }) |word| {
        if (!std.mem.startsWith(u8, w, word)) continue;
        const rest = std.mem.trimStart(u8, w[word.len..], SPACE);
        const name = ident_prefix(rest);
        const after = std.mem.trimStart(u8, rest[name.len..], SPACE);
        if (name.len > 0 and std.mem.startsWith(u8, after, "=") and
            (contains(after, "=>") or contains(after, "function")))
        {
            return .{ .name = name, .kind = .function };
        }
        return null;
    }
    if (std.mem.find(u8, w, "= function")) |eq| {
        if (eq > 0) {
            const head = w[0..eq];
            const left = std.mem.trim(u8, trim_prefix(head, "local "), SPACE);
            if (is_dotted(left)) return .{ .name = left, .kind = .function };
        }
    }
    return c_like(line, w);
}

/// `[type words] name(args) {`: a line with "(" whose head is not a keyword and has no "=" or ";".
fn c_like(line: []const u8, w: []const u8) ?Decl {
    const open = std.mem.findScalar(u8, w, '(') orelse return null;
    if (open == 0 or contains(w, ";") or std.mem.findScalar(u8, w[0..open], '=') != null) {
        return null;
    }
    if (!std.mem.endsWith(u8, w, "{") and !std.mem.endsWith(u8, w, ")")) return null;
    // A call that takes a callback, it("...", () => {) or describe("x", function() {.
    const args = std.mem.trimStart(u8, w[open + 1 ..], SPACE);
    if (args.len > 0 and (args[0] == '"' or args[0] == '\'' or args[0] == '`')) return null;
    for ([_][]const u8{ "=>", "function(", "function (" }) |callback| {
        if (contains(w[open..], callback)) return null;
    }
    const first_word = w[0 .. std.mem.findAny(u8, w, " (\t") orelse 0];
    if (listed(&HEAD_KEYWORDS, first_word)) return null;
    const head = std.mem.trimEnd(u8, w[0..open], SPACE);
    var j = head.len;
    while (j > 0 and is_ident_byte(head[j - 1])) j -= 1;
    const name = head[j..];
    if (name.len == 0 or (name[0] >= '0' and name[0] <= '9')) return null;
    if (listed(&NAME_KEYWORDS, name)) return null;
    // A call on its own line, not a declaration.
    if (j == 0 and !std.mem.endsWith(u8, w, "{")) return null;
    if (j > 0) {
        const before = std.mem.trimEnd(u8, head[0..j], SPACE);
        if (before.len == 0) return null;
        for ([_][]const u8{ ".", "->", ",", "(" }) |end| {
            if (std.mem.endsWith(u8, before, end)) return null;
        }
        for (BEFORE_KEYWORDS) |keyword| {
            if (std.mem.endsWith(u8, before, keyword)) return null;
        }
    }
    const top = line[0] != ' ' and line[0] != '\t';
    return .{ .name = name, .kind = if (top) .function else .method };
}

/// The 1-based last line of the declaration that starts at `first`: its closing brace; for a
/// header that ends in ":" the last line indented more than it; else `first` (a constant, a
/// declaration without a body).
pub fn decl_end(lines: []const []const u8, first: usize) usize {
    if (first < 1 or first > lines.len) return first;
    const head = lines[first - 1];
    const indent = indent_of(head);
    const h = std.mem.trimEnd(u8, head, SPACE);
    var depth = braces(h);
    const end = @min(lines.len, first + SCAN_MAX);
    if (depth > 0 or (depth == 0 and std.mem.endsWith(u8, h, "{"))) {
        var i = first;
        while (i < end) : (i += 1) {
            depth += braces(lines[i]);
            if (depth <= 0) return i + 1;
        }
        return first;
    }
    if (std.mem.endsWith(u8, h, "(") or std.mem.endsWith(u8, h, ",")) {
        // A header over several lines: its body opens later.
        var i = first;
        while (i < @min(lines.len, first + HEADER_LINES_MAX)) : (i += 1) {
            const s = std.mem.trimEnd(u8, lines[i], SPACE);
            if (std.mem.endsWith(u8, s, "{") or std.mem.endsWith(u8, s, ":")) {
                return decl_end_from(lines, first, i + 1, indent);
            }
        }
        return first;
    }
    if (std.mem.endsWith(u8, h, ":") or
        (first < lines.len and std.mem.eql(u8, std.mem.trim(u8, lines[first], SPACE), "{")))
    {
        return decl_end_from(lines, first, first, indent);
    }
    // A body by indentation that a keyword closes (Lua, Ruby "end"): the lines indented more,
    // then the closing line.
    if (first < lines.len and indent_of(lines[first]) > indent and
        indent_of(lines[first]) < BLANK_INDENT)
    {
        var last = first + 1;
        var i = first + 1;
        while (i < end) : (i += 1) {
            const s = std.mem.trim(u8, lines[i], SPACE);
            if (s.len == 0) continue;
            if (indent_of(lines[i]) <= indent) {
                if (std.mem.eql(u8, s, "end")) last = i + 1;
                break;
            }
            last = i + 1;
        }
        return last;
    }
    return first;
}

fn decl_end_from(lines: []const []const u8, first: usize, open_line: usize, indent: i64) usize {
    assert(open_line >= first);
    const s = std.mem.trimEnd(u8, lines[open_line - 1], SPACE);
    if (std.mem.endsWith(u8, s, ":")) {
        // A body by indentation.
        var last = open_line;
        var i = open_line;
        while (i < @min(lines.len, open_line + SCAN_MAX)) : (i += 1) {
            if (std.mem.trim(u8, lines[i], SPACE).len == 0) continue;
            if (indent_of(lines[i]) <= indent) break;
            last = i + 1;
        }
        return last;
    }
    var depth: i64 = 0;
    var i = first - 1;
    while (i < @min(lines.len, first + SCAN_MAX)) : (i += 1) {
        depth += braces(lines[i]);
        if (i + 1 >= open_line and depth <= 0) return i + 1;
    }
    return first;
}

/// The innermost declaration whose range holds `line` (1-based); null when none. A file with a
/// NUL in its first 8 KiB is binary: nothing encloses anything there.
pub fn enclosing(lines: []const []const u8, line: usize) ?Range {
    if (line < 1 or line > lines.len) return null;
    var seen: usize = 0;
    for (lines) |l| {
        if (std.mem.findScalar(u8, l, 0) != null) return null;
        seen += l.len + 1;
        if (seen >= BINARY_SCAN_BYTES) break;
    }
    // A declaration that holds the line is indented less, or is the line itself.
    var limit = indent_of(lines[line - 1]) + 1;
    const floor = if (line > SCAN_MAX) line - SCAN_MAX else 1;
    var i = line;
    while (i >= floor) : (i -= 1) {
        if (limit <= 1 and i != line) {
            // Only indent 0 is left: the nearest declaration there decides.
            const d = top_at(lines, i);
            if (d < floor) return null;
            const last = decl_end(lines, d);
            if (last < line) return null;
            const decl = decl_at(lines[d - 1]) orelse return null;
            return .{ .decl = decl, .first = d, .last = last };
        }
        const blank = std.mem.trim(u8, lines[i - 1], SPACE).len == 0;
        if (!blank) {
            const ind = @min(indent_of(lines[i - 1]), BLANK_INDENT - 1);
            if (ind < limit or i == line) {
                if (decl_at(lines[i - 1])) |decl| {
                    const last = decl_end(lines, i);
                    if (last >= line) return .{ .decl = decl, .first = i, .last = last };
                    if (ind == 0) return null;
                    limit = @min(limit, ind);
                } else if (i != line) {
                    // A line less indented bounds the next candidates.
                    limit = @min(limit, ind + 1);
                }
            }
        }
        if (i == 1) break;
    }
    return null;
}

/// The nearest declaration at indent 0 at or above line `from` (1-based); 0 when none.
fn top_at(lines: []const []const u8, from: usize) usize {
    var j = from;
    while (j >= 1) : (j -= 1) {
        const l = lines[j - 1];
        const blank = std.mem.trim(u8, l, SPACE).len == 0;
        if (!blank and indent_of(l) == 0 and decl_at(l) != null) return j;
        if (j == 1) break;
    }
    return 0;
}

/// The 1-based line that declares `name` (decl_at names it), else the first line that holds it as
/// a word; null: none.
pub fn find_decl(lines: []const []const u8, name: []const u8) ?usize {
    assert(name.len > 0);
    var first: ?usize = null;
    for (lines, 1..) |l, number| {
        if (!has_word(l, name)) continue;
        if (decl_at(l)) |decl| {
            if (std.mem.eql(u8, decl.name, name)) return number;
        }
        if (first == null) first = number;
    }
    return first;
}

fn has_word(s: []const u8, w: []const u8) bool {
    var offset: usize = 0;
    // Each loop moves offset forward by at least one byte.
    while (offset <= s.len) {
        const i = std.mem.find(u8, s[offset..], w) orelse return false;
        const a = offset + i;
        const e = a + w.len;
        if ((a == 0 or !is_word_byte(s[a - 1])) and (e == s.len or !is_word_byte(s[e]))) {
            return true;
        }
        offset = a + 1;
    }
    return false;
}

fn is_word_byte(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

/// The brace depth a line adds: braces in strings and after a // comment do not count.
fn braces(s: []const u8) i64 {
    var n: i64 = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (quote != 0) {
            if (ch == '\\') {
                i += 1;
            } else if (ch == quote) {
                quote = 0;
            }
            continue;
        }
        switch (ch) {
            '"', '`' => quote = ch,
            // A char literal, not a Rust lifetime.
            '\'' => if (i + 2 < s.len and (s[i + 2] == '\'' or s[i + 1] == '\\')) {
                quote = ch;
            },
            '/' => if (i + 1 < s.len and s[i + 1] == '/') return n,
            '{' => n += 1,
            '}' => n -= 1,
            else => {},
        }
    }
    return n;
}

/// Spaces count 1 and tabs 4; a blank line is BLANK_INDENT.
fn indent_of(s: []const u8) i64 {
    var n: i64 = 0;
    for (s) |ch| switch (ch) {
        ' ' => n += 1,
        '\t' => n += 4,
        else => return n,
    };
    return BLANK_INDENT;
}

fn is_ident_byte(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c) or c >= 0x80;
}

fn is_ident(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!is_ident_byte(c)) return false;
    return true;
}

/// A name or a dotted path of names (M.run, self.x).
fn is_dotted(s: []const u8) bool {
    if (s.len == 0 or s[0] == '.' or s[s.len - 1] == '.') return false;
    for (s) |c| if (!is_ident_byte(c) and c != '.') return false;
    return true;
}

fn ident_prefix(s: []const u8) []const u8 {
    var j: usize = 0;
    while (j < s.len) : (j += 1) {
        const c = s[j];
        const inner_colon = c == ':' and j + 1 < s.len and is_ident_byte(s[j + 1]) and j > 0;
        if (!is_ident_byte(c) and c != '.' and !inner_colon) break;
    }
    return std.mem.trimEnd(u8, s[0..j], ".:");
}

fn trim_prefix(s: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else s;
}

fn contains(s: []const u8, part: []const u8) bool {
    return std.mem.find(u8, s, part) != null;
}

fn listed(words: []const []const u8, word: []const u8) bool {
    for (words) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

const testing = std.testing;

test "decl lines: blame ranges of go, python, lua and odin declarations" {
    const go = [_][]const u8{
        "package a",
        "",
        "// parse_args reads the flags.",
        "func parse_args(argv []string) int {",
        "\tcount := 0",
        "\tfor _, arg := range argv {",
        "\t\tif arg != \"\" {",
        "\t\t\tcount += 1",
        "\t\t}",
        "\t}",
        "\treturn count",
        "}",
        "",
        "func main() {",
        "\t_ = parse_args([]string{\"-v\", \"x\"})",
        "}",
    };
    try testing.expectEqual(4, find_decl(&go, "parse_args").?);
    try testing.expectEqual(12, decl_end(&go, 4));
    try testing.expectEqual(.function, enclosing(&go, 4).?.decl.kind);
    try testing.expectEqual(5, find_decl(&go, "count").?);
    try testing.expectEqualStrings("parse_args", enclosing(&go, 5).?.decl.name);
    try testing.expectEqual(5, decl_end(&go, 5));
    try testing.expectEqual(null, find_decl(&go, "nope"));
    try testing.expectEqual(null, find_decl(&go, "parse"));
    const python = [_][]const u8{
        "class A:", "    def run(self):", "        return 1", "", "x = 2",
    };
    try testing.expectEqual(3, decl_end(&python, 1));
    try testing.expectEqual(.method, decl_at("func (r *T) Name() {").?.kind);
    try testing.expectEqual(.class, decl_at(python[0]).?.kind);
    const lua = [_][]const u8{ "local function f()", "  return 1", "end" };
    try testing.expectEqual(3, decl_end(&lua, 1));
    try testing.expectEqual(.proc, decl_at("parse_args :: proc() {}").?.kind);
    try testing.expectEqual(null, decl_at("if (x) {"));
    try testing.expectEqual(null, decl_at("foo(bar)"));
}
