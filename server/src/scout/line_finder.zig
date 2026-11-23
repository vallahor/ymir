//! The line finder: definitions and references from the lines of a file, by language. It knows
//! the definition forms of each language it lists (a function, a type, a test, a heading) and
//! finds where a definition ends by its braces, its indentation or its `end`. It needs no
//! grammar, so it is the fallback for every file a syntax tree finder does not know.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Finder = @import("finder.zig");

const Def = Finder.Def;
const DefKind = Finder.DefKind;
const Ref = Finder.Ref;

/// The most lines a definition without braces may take before its end is the line itself.
const OPEN_LINES_MAX: u32 = 40;
/// The prefixes ("pub ", "export ", ...) one line may stack before its keyword.
const PREFIXES_MAX: u32 = 6;

pub const Syntax = enum { zig, lua, odin, go, python, js, rust, c, shell, ruby, markdown };

const Ending = enum { braces, indent, indent_end, heading };

pub const Language =
    enum {
        zig,
        lua,
        odin,
        go,
        python,
        javascript,
        typescript,
        rust,
        c,
        cpp,
        shell,
        ruby,
        markdown,
        json,
        yaml,
        toml,
    };

const Extension = struct { extension: []const u8, language: Language, syntax: ?Syntax };

/// The languages scout knows by file extension; json, yaml and toml have no definitions.
const EXTENSIONS = [_]Extension{
    .{ .extension = ".zig", .language = .zig, .syntax = .zig },
    .{ .extension = ".zon", .language = .zig, .syntax = null },
    .{ .extension = ".lua", .language = .lua, .syntax = .lua },
    .{ .extension = ".odin", .language = .odin, .syntax = .odin },
    .{ .extension = ".go", .language = .go, .syntax = .go },
    .{ .extension = ".py", .language = .python, .syntax = .python },
    .{ .extension = ".js", .language = .javascript, .syntax = .js },
    .{ .extension = ".mjs", .language = .javascript, .syntax = .js },
    .{ .extension = ".cjs", .language = .javascript, .syntax = .js },
    .{ .extension = ".jsx", .language = .javascript, .syntax = .js },
    .{ .extension = ".ts", .language = .typescript, .syntax = .js },
    .{ .extension = ".tsx", .language = .typescript, .syntax = .js },
    .{ .extension = ".rs", .language = .rust, .syntax = .rust },
    .{ .extension = ".c", .language = .c, .syntax = .c },
    .{ .extension = ".h", .language = .c, .syntax = .c },
    .{ .extension = ".cc", .language = .cpp, .syntax = .c },
    .{ .extension = ".cpp", .language = .cpp, .syntax = .c },
    .{ .extension = ".hpp", .language = .cpp, .syntax = .c },
    .{ .extension = ".sh", .language = .shell, .syntax = .shell },
    .{ .extension = ".bash", .language = .shell, .syntax = .shell },
    .{ .extension = ".rb", .language = .ruby, .syntax = .ruby },
    .{ .extension = ".md", .language = .markdown, .syntax = .markdown },
    .{ .extension = ".json", .language = .json, .syntax = null },
    .{ .extension = ".jsonl", .language = .json, .syntax = null },
    .{ .extension = ".yaml", .language = .yaml, .syntax = null },
    .{ .extension = ".yml", .language = .yaml, .syntax = null },
    .{ .extension = ".toml", .language = .toml, .syntax = null },
};

fn language_entry(path: []const u8) ?Extension {
    const base = path[(std.mem.findScalarLast(
        u8,
        path,
        '/',
    ) orelse return language_at(path)) + 1 ..];
    return language_at(base);
}

fn language_at(base: []const u8) ?Extension {
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return null;
    for (EXTENSIONS) |entry| {
        if (std.ascii.eqlIgnoreCase(base[dot..], entry.extension)) return entry;
    }
    return null;
}

/// The language of a path, or null.
pub fn language_of(path: []const u8) ?Language {
    return if (language_entry(path)) |entry| entry.language else null;
}

/// The syntax the line finder reads for a path, or null.
pub fn syntax_of(path: []const u8) ?Syntax {
    return if (language_entry(path)) |entry| entry.syntax else null;
}

fn ending_of(syntax: Syntax) Ending {
    return switch (syntax) {
        .python => .indent,
        .lua, .ruby => .indent_end,
        .markdown => .heading,
        else => .braces,
    };
}

pub const LineFinder = struct {
    const VTABLE: Finder.VTable = .{ .defs = defs_entry, .refs = refs_entry, .knows = knows_entry };

    pub fn finder(line_finder: *LineFinder) Finder {
        return .{ .context = line_finder, .vtable = &VTABLE };
    }

    fn defs_entry(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
    ) Allocator.Error!?[]const Def {
        _ = context;
        const syntax = syntax_of(path) orelse return null;
        return try defs(arena, syntax, data);
    }

    fn refs_entry(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
        name: []const u8,
    ) Allocator.Error!?[]const Ref {
        _ = context;
        const syntax = syntax_of(path) orelse return null;
        return try refs(arena, syntax, data, name);
    }

    fn knows_entry(context: *anyopaque, path: []const u8) bool {
        _ = context;
        return syntax_of(path) != null;
    }
};

/// The lines of `data`, without their line ends.
pub fn split_lines(arena: Allocator, data: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));
    }
    // A last line end gives no line after it.
    if (lines.items.len > 1 and data.len > 0 and data[data.len - 1] == '\n') _ = lines.pop();
    return lines.items;
}

const Found = struct { name: []const u8, kind: DefKind };

/// The definitions of `data`, in line order.
pub fn defs(arena: Allocator, syntax: Syntax, data: []const u8) Allocator.Error![]const Def {
    const lines = try split_lines(arena, data);
    var out: std.ArrayList(Def) = .empty;
    var fenced = false;
    for (lines, 0..) |line, index| {
        if (syntax == .markdown) {
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) fenced = !fenced;
            if (fenced) continue;
        }
        const match = match_line(syntax, line) orelse continue;
        const first: u32 = @intCast(index + 1);
        const last = end_line(syntax, lines, index, line);
        assert(last >= first);
        try out.append(
            arena,
            .{ .name = match.name, .kind = match.kind, .first = first, .last = last },
        );
    }
    return out.items;
}

/// The uses of `name` (its last part after `.` or `:`) as a whole word, one per line; the lines
/// that define it are left out.
pub fn refs(
    arena: Allocator,
    syntax: Syntax,
    data: []const u8,
    name: []const u8,
) Allocator.Error![]const Ref {
    var word = name;
    if (std.mem.findLastAny(u8, word, ".:")) |cut| word = word[cut + 1 ..];
    var out: std.ArrayList(Ref) = .empty;
    if (word.len == 0) return out.items;
    const lines = try split_lines(arena, data);
    for (lines, 0..) |line, index| {
        const at = find_word(line, word) orelse continue;
        if (match_line(syntax, line)) |match| {
            if (same_name(match.name, name, word)) continue;
        }
        var kind: Finder.RefKind = .ref;
        if (is_comment(syntax, line)) {
            kind = .comment;
        } else {
            const after = std.mem.trimStart(u8, line[at + word.len ..], " ");
            if (after.len > 0 and after[0] == '(') kind = .call;
        }
        try out.append(arena, .{ .line = @intCast(index + 1), .kind = kind });
    }
    return out.items;
}

/// A definition named `name`, or `word` after a `.` or `:` (a method of a table or a class).
fn same_name(defined: []const u8, name: []const u8, word: []const u8) bool {
    if (std.mem.eql(u8, defined, name) or std.mem.eql(u8, defined, word)) return true;
    if (defined.len <= word.len or !std.mem.endsWith(u8, defined, word)) return false;
    const before = defined[defined.len - word.len - 1];
    return before == '.' or before == ':';
}

fn is_word_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The first place of `word` in `line` with no word byte on either side.
fn find_word(line: []const u8, word: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, word)) |at| {
        const before_ok = at == 0 or !is_word_byte(line[at - 1]);
        const end = at + word.len;
        const after_ok = end >= line.len or !is_word_byte(line[end]);
        if (before_ok and after_ok) return at;
        from = at + 1;
    }
    return null;
}

fn is_comment(syntax: Syntax, line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    return switch (syntax) {
        .python, .shell, .ruby => std.mem.startsWith(u8, t, "#"),
        .lua => std.mem.startsWith(u8, t, "--"),
        .markdown => false,
        else => std.mem.startsWith(u8, t, "//") or std.mem.startsWith(
            u8,
            t,
            "/*",
        ) or std.mem.startsWith(u8, t, "*"),
    };
}

fn indent_of(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
    return n;
}

fn blank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

/// `rest` after `word` and the blanks that follow it, or null when `rest` does not start with
/// `word` and a blank.
fn after_word(rest: []const u8, word: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rest, word)) return null;
    if (rest.len == word.len) return null;
    if (rest[word.len] != ' ' and rest[word.len] != '\t') return null;
    return std.mem.trimStart(u8, rest[word.len..], " \t");
}

/// The identifier at the start of `rest` ("" when none); `extra` lists more name bytes.
fn ident(rest: []const u8, extra: []const u8) []const u8 {
    var n: usize = 0;
    while (n < rest.len) : (n += 1) {
        const c = rest[n];
        if (is_word_byte(c)) continue;
        if (std.mem.findScalar(u8, extra, c) != null) continue;
        break;
    }
    if (n > 0 and std.ascii.isDigit(rest[0])) return "";
    return rest[0..n];
}

fn strip_prefixes(rest: []const u8, prefixes: []const []const u8) []const u8 {
    var t = rest;
    var round: u32 = 0;
    outer: while (round < PREFIXES_MAX) : (round += 1) {
        for (prefixes) |prefix| {
            if (after_word(t, prefix)) |next| {
                t = next;
                continue :outer;
            }
        }
        break;
    }
    return t;
}

fn starts_any(rest: []const u8, words: []const []const u8) bool {
    for (words) |word| {
        if (std.mem.startsWith(u8, rest, word)) return true;
    }
    return false;
}

fn named(name: []const u8, kind: DefKind) ?Found {
    if (name.len == 0) return null;
    return .{ .name = name, .kind = kind };
}

/// The definition the line starts, or null.
pub fn match_line(syntax: Syntax, line: []const u8) ?Found {
    const indent = indent_of(line);
    const t = line[indent..];
    if (t.len == 0) return null;
    return switch (syntax) {
        .zig => match_zig(t, indent),
        .lua => match_lua(t),
        .odin => match_odin(t, indent),
        .go => match_go(t),
        .python => match_python(t),
        .js => match_js(t),
        .rust => match_rust(t),
        .c => if (indent == 0) match_c(t) else null,
        .shell => match_shell(t),
        .ruby => match_ruby(t),
        .markdown => match_heading(t),
    };
}

fn match_zig(line: []const u8, indent: usize) ?Found {
    const t = strip_prefixes(line, &.{ "pub", "export", "extern", "inline", "noinline" });
    if (after_word(t, "fn")) |rest| return named(ident(rest, ""), .function);
    if (after_word(t, "test")) |rest| {
        if (rest.len > 1 and rest[0] == '"') {
            const end = std.mem.findScalarPos(u8, rest, 1, '"') orelse return null;
            return named(rest[1..end], .@"test");
        }
        return named(ident(rest, ""), .@"test");
    }
    const rest = after_word(t, "const") orelse after_word(t, "var") orelse return null;
    const name = ident(rest, "");
    if (name.len == 0) return null;
    const eq = std.mem.findScalar(u8, rest, '=') orelse return null;
    const value = std.mem.trimStart(u8, rest[eq + 1 ..], " ");
    if (starts_any(
        value,
        &.{
            "struct",
            "enum",
            "union",
            "opaque",
            "packed struct",
            "extern struct",
            "error{",
            "error {",
        },
    )) {
        return named(name, .type);
    }
    if (indent == 0 and !std.mem.startsWith(u8, value, "@import")) return named(name, .constant);
    return null;
}

fn match_lua(line: []const u8) ?Found {
    const t = strip_prefixes(line, &.{"local"});
    if (after_word(t, "function")) |rest| return named(ident(rest, ".:"), .function);
    const name = ident(t, ".:");
    if (name.len == 0) return null;
    const rest = std.mem.trimStart(u8, t[name.len..], " ");
    if (rest.len == 0 or rest[0] != '=') return null;
    const value = std.mem.trimStart(u8, rest[1..], " ");
    if (std.mem.startsWith(u8, value, "function")) return named(name, .function);
    return null;
}

fn match_odin(line: []const u8, indent: usize) ?Found {
    const name = ident(line, "");
    if (name.len == 0) return null;
    const rest = std.mem.trimStart(u8, line[name.len..], " ");
    if (!std.mem.startsWith(u8, rest, "::")) return null;
    const value = std.mem.trimStart(u8, rest[2..], " ");
    if (std.mem.startsWith(u8, value, "proc") or std.mem.startsWith(
        u8,
        value,
        "#force_inline proc",
    )) return named(name, .procedure);
    if (starts_any(
        value,
        &.{ "struct", "enum", "union", "distinct", "bit_set", "bit_field" },
    )) return named(name, .type);
    if (indent == 0) return named(name, .constant);
    return null;
}

fn match_go(line: []const u8) ?Found {
    if (after_word(line, "func")) |rest_func| {
        var rest = rest_func;
        var kind: DefKind = .function;
        if (rest.len > 0 and rest[0] == '(') {
            const close = std.mem.findScalar(u8, rest, ')') orelse return null;
            rest = std.mem.trimStart(u8, rest[close + 1 ..], " ");
            kind = .method;
        }
        return named(ident(rest, ""), kind);
    }
    if (after_word(line, "type")) |rest| return named(ident(rest, ""), .type);
    return null;
}

fn match_python(line: []const u8) ?Found {
    const t = strip_prefixes(line, &.{"async"});
    if (after_word(t, "def")) |rest| return named(ident(rest, ""), .function);
    if (after_word(t, "class")) |rest| return named(ident(rest, ""), .class);
    return null;
}

fn match_js(line: []const u8) ?Found {
    const t = strip_prefixes(line, &.{ "export", "default", "declare", "async", "abstract" });
    if (std.mem.startsWith(u8, t, "function")) {
        var rest = t["function".len..];
        rest = std.mem.trimStart(u8, rest, " *");
        return named(ident(rest, "$"), .function);
    }
    if (after_word(t, "class")) |rest| return named(ident(rest, "$"), .class);
    if (after_word(t, "interface")) |rest| return named(ident(rest, "$"), .type);
    if (after_word(t, "enum")) |rest| return named(ident(rest, "$"), .type);
    if (after_word(t, "type")) |rest| {
        const name = ident(rest, "$");
        const tail = std.mem.trimStart(u8, rest[name.len..], " ");
        if (tail.len > 0 and (tail[0] == '=' or tail[0] == '<')) return named(name, .type);
        return null;
    }
    const rest = after_word(t, "const") orelse after_word(t, "let") orelse after_word(
        t,
        "var",
    ) orelse return null;
    const name = ident(rest, "$");
    if (name.len == 0) return null;
    const eq = std.mem.findScalar(u8, rest, '=') orelse return null;
    const value = std.mem.trimStart(u8, rest[eq + 1 ..], " ");
    if (std.mem.startsWith(u8, value, "function") or std.mem.find(
        u8,
        value,
        "=>",
    ) != null) return named(name, .function);
    return null;
}

fn match_rust(line: []const u8) ?Found {
    var t = line;
    if (std.mem.startsWith(u8, t, "pub(")) {
        const close = std.mem.findScalar(u8, t, ')') orelse return null;
        t = std.mem.trimStart(u8, t[close + 1 ..], " ");
    }
    t = strip_prefixes(t, &.{ "pub", "async", "unsafe", "const", "extern" });
    if (std.mem.startsWith(u8, t, "extern \"")) {
        const close = std.mem.findScalarPos(u8, t, 8, '"') orelse return null;
        t = std.mem.trimStart(u8, t[close + 1 ..], " ");
    }
    if (after_word(t, "fn")) |rest| return named(ident(rest, ""), .function);
    for ([_][]const u8{ "struct", "enum", "trait", "union", "type" }) |word| {
        if (after_word(t, word)) |rest| return named(ident(rest, ""), .type);
    }
    if (after_word(t, "mod")) |rest| return named(ident(rest, ""), .module);
    if (after_word(t, "macro_rules!")) |rest| return named(ident(rest, ""), .macro);
    return null;
}

fn match_c(line: []const u8) ?Found {
    if (starts_any(line, &.{ "#", "//", "/*", "*", "}", "{" })) return null;
    for ([_][]const u8{ "struct", "enum", "union" }) |word| {
        if (after_word(line, word)) |rest| {
            const name = ident(rest, "");
            if (std.mem.findScalar(u8, rest, '{') != null) return named(name, .type);
            if (std.mem.findScalar(u8, rest, '(') == null) return null;
        }
    }
    if (std.mem.startsWith(u8, line, "typedef")) return null;
    const open = std.mem.findScalar(u8, line, '(') orelse return null;
    const end = std.mem.trimEnd(u8, line, " \t");
    if (end.len > 0 and end[end.len - 1] == ';') return null;
    var at = open;
    while (at > 0 and line[at - 1] == ' ') at -= 1;
    var start = at;
    while (start > 0 and (is_word_byte(line[start - 1]) or line[start - 1] == ':')) start -= 1;
    const name = line[start..at];
    if (start == 0) return null; // a call or a macro use: no return type before the name
    for ([_][]const u8{ "if", "while", "for", "switch", "return", "sizeof" }) |word| {
        if (std.mem.eql(u8, name, word)) return null;
    }
    return named(name, .function);
}

fn match_shell(line: []const u8) ?Found {
    if (after_word(line, "function")) |rest| return named(ident(rest, "-"), .function);
    const name = ident(line, "-");
    if (name.len == 0) return null;
    const rest = std.mem.trimStart(u8, line[name.len..], " ");
    if (std.mem.startsWith(u8, rest, "()")) return named(name, .function);
    return null;
}

fn match_ruby(line: []const u8) ?Found {
    if (after_word(line, "def")) |rest| return named(ident(rest, ".?!"), .method);
    if (after_word(line, "class")) |rest| return named(ident(rest, ":"), .class);
    if (after_word(line, "module")) |rest| return named(ident(rest, ":"), .module);
    return null;
}

fn match_heading(line: []const u8) ?Found {
    var level: usize = 0;
    while (level < line.len and line[level] == '#') level += 1;
    if (level == 0 or level > 6 or level >= line.len or line[level] != ' ') return null;
    return named(std.mem.trim(u8, line[level..], " \t#"), .heading);
}

fn heading_level(line: []const u8) usize {
    var level: usize = 0;
    while (level < line.len and line[level] == '#') level += 1;
    if (level == 0 or level > 6 or level >= line.len or line[level] != ' ') return 0;
    return level;
}

/// The last line (from 1) of the definition that starts at `lines[index]`.
fn end_line(syntax: Syntax, lines: []const []const u8, index: usize, line: []const u8) u32 {
    const total: u32 = @intCast(lines.len);
    const first: u32 = @intCast(index + 1);
    switch (ending_of(syntax)) {
        .braces => return braces_end(syntax, lines, index),
        .indent => {
            const indent = indent_of(line);
            var last = first;
            for (lines[index + 1 ..], index + 2..) |next, number| {
                if (blank(next)) continue;
                if (indent_of(next) <= indent) break;
                last = @intCast(number);
            }
            return last;
        },
        .indent_end => {
            const indent = indent_of(line);
            const trimmed = std.mem.trimEnd(u8, line, " \t;)");
            if (std.mem.endsWith(u8, trimmed, " end")) return first;
            var last = first;
            for (lines[index + 1 ..], index + 2..) |next, number| {
                if (blank(next)) continue;
                if (indent_of(next) <= indent) {
                    const t = next[indent_of(next)..];
                    if (std.mem.startsWith(u8, t, "end")) last = @intCast(number);
                    break;
                }
                last = @intCast(number);
            }
            return last;
        },
        .heading => {
            const level = heading_level(line[indent_of(line)..]);
            var fenced = false;
            for (lines[index + 1 ..], index + 1..) |next, number| {
                if (std.mem.startsWith(
                    u8,
                    std.mem.trimStart(u8, next, " "),
                    "```",
                )) fenced = !fenced;
                if (fenced) continue;
                const other = heading_level(next);
                if (other > 0 and other <= level) return @intCast(@max(number, first));
            }
            return total;
        },
    }
}

/// Braces: the line where the first opened brace closes. A definition that opens none ends at
/// the first line that ends at depth 0 and does not go on (a `,`, `(` or `=` at its end).
fn braces_end(syntax: Syntax, lines: []const []const u8, index: usize) u32 {
    var depth: i32 = 0;
    var parens: i32 = 0;
    var opened = false;
    var number = index;
    while (number < lines.len) : (number += 1) {
        const line = lines[number];
        const t = std.mem.trimStart(u8, line, " \t");
        if (syntax == .zig and std.mem.startsWith(u8, t, "\\\\")) continue;
        var quote: u8 = 0;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (quote != 0) {
                if (c == '\\') {
                    i += 1;
                } else if (c == quote) {
                    quote = 0;
                }
                continue;
            }
            switch (c) {
                '"' => quote = '"',
                '\'' => if (syntax != .rust) {
                    quote = '\'';
                },
                '`' => if (syntax == .js or syntax == .go) {
                    quote = '`';
                },
                '/' => if (i + 1 < line.len and line[i + 1] == '/') break,
                '#' => if (syntax == .shell) break,
                '{' => {
                    depth += 1;
                    opened = true;
                },
                '}' => depth -= 1,
                '(' => parens += 1,
                ')' => parens -= 1,
                else => {},
            }
        }
        if (opened and depth <= 0) return @intCast(number + 1);
        if (!opened and depth <= 0 and parens <= 0) {
            const end = std.mem.trimEnd(u8, line, " \t");
            const goes_on = end.len > 0 and std.mem.findScalar(
                u8,
                ",(=|&+",
                end[end.len - 1],
            ) != null;
            if (!goes_on) {
                // A signature whose brace opens on the next line (C, Go, Rust).
                if (number + 1 < lines.len) {
                    const next = std.mem.trim(u8, lines[number + 1], " \t");
                    if (next.len > 0 and next[0] == '{') continue;
                }
                return @intCast(number + 1);
            }
        }
        if (!opened and number - index + 1 >= OPEN_LINES_MAX) return @intCast(index + 1);
    }
    return @intCast(lines.len);
}

test "line finder: zig, lua, python and markdown definitions with their last lines" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const zig_source =
        \\const std = @import("std");
        \\pub const Point = struct {
        \\    x: u32,
        \\    pub fn sum(p: Point) u32 {
        \\        return p.x; // }
        \\    }
        \\};
        \\const LIMIT = 4;
        \\test "sum" {
        \\    _ = "{";
        \\}
        \\
    ;
    const z = try defs(arena, .zig, zig_source);
    try std.testing.expectEqual(@as(usize, 4), z.len);
    try std.testing.expectEqualStrings("Point", z[0].name);
    try std.testing.expectEqual(DefKind.type, z[0].kind);
    try std.testing.expectEqual(@as(u32, 7), z[0].last);
    try std.testing.expectEqualStrings("sum", z[1].name);
    try std.testing.expectEqual(@as(u32, 4), z[1].first);
    try std.testing.expectEqual(@as(u32, 6), z[1].last);
    try std.testing.expectEqualStrings("LIMIT", z[2].name);
    try std.testing.expectEqual(@as(u32, 8), z[2].last);
    try std.testing.expectEqual(DefKind.@"test", z[3].kind);
    try std.testing.expectEqual(@as(u32, 11), z[3].last);
    const l = try defs(
        arena,
        .lua,
        "local function f(a)\n  if a then\n    return 1\n  end\nend\nM.g = function() end\n",
    );
    try std.testing.expectEqual(@as(usize, 2), l.len);
    try std.testing.expectEqual(@as(u32, 5), l[0].last);
    try std.testing.expectEqualStrings("M.g", l[1].name);
    try std.testing.expectEqual(@as(u32, 6), l[1].last);
    const p = try defs(arena, .python, "class A:\n    def run(self):\n        pass\n\nx = 1\n");
    try std.testing.expectEqual(@as(u32, 3), p[0].last);
    try std.testing.expectEqual(@as(u32, 3), p[1].last);
    const m = try defs(arena, .markdown, "# Top\ntext\n## Sub\n```\n# not\n```\n# Next\n");
    try std.testing.expectEqual(@as(usize, 3), m.len);
    try std.testing.expectEqual(@as(u32, 6), m[0].last);
    try std.testing.expectEqual(@as(u32, 6), m[1].last);
    try std.testing.expectEqualStrings("Next", m[2].name);
}

test "line finder: go types without braces end on their line; C signatures; references by kind" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const g = try defs(
        arena,
        .go,
        "type ID int\nfunc (s *S) Run(a int,\n\tb int) error {\n\treturn nil\n}\n",
    );
    try std.testing.expectEqual(@as(u32, 1), g[0].last);
    try std.testing.expectEqual(DefKind.method, g[1].kind);
    try std.testing.expectEqual(@as(u32, 5), g[1].last);
    const c = try defs(
        arena,
        .c,
        "int add(int a, int b)\n{\n  return a + b;\n}\nint add(int a, int b);\n",
    );
    try std.testing.expectEqual(@as(usize, 1), c.len);
    try std.testing.expectEqual(@as(u32, 4), c[0].last);
    const r = try refs(
        arena,
        .zig,
        "fn run() void {}\n// run it\nconst x = run();\nconst running = 1;\nx.run = 2;\n",
        "run",
    );
    try std.testing.expectEqual(@as(usize, 3), r.len);
    try std.testing.expectEqual(Finder.RefKind.comment, r[0].kind);
    try std.testing.expectEqual(Finder.RefKind.call, r[1].kind);
    try std.testing.expectEqual(@as(u32, 5), r[2].line);
    try std.testing.expectEqual(Finder.RefKind.ref, r[2].kind);
}
