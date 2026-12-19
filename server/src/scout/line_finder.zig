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
    guess_unknown: bool = false,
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
        const reader: *LineFinder = @ptrCast(@alignCast(context));
        const syntax = syntax_of(path) orelse
            return if (reader.guess_unknown) try guess_defs(arena, data) else null;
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
    return named(std.mem.trim(u8, line[level..], " \t#"), .section);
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

// guesses -------------------------------------------------------------------------------------

/// Lines one guessed definition's end search reads.
const GUESS_SCAN_MAX: usize = 4000;
/// Lines a guessed header over several lines may take before its body opens.
const GUESS_HEADER_LINES_MAX: usize = 40;
/// Bytes of one guessed signature.
const GUESS_SIGNATURE_BYTES_MAX: usize = 160;
/// The width of a tab in a guessed indent.
const GUESS_TAB_WIDTH: usize = 4;
/// The indent of a blank line: more than every other line's.
const GUESS_BLANK_INDENT: usize = 1 << 30;

const GUESS_MODIFIERS = [_][]const u8{
    "export ", "default ", "pub ",    "pub(crate) ", "async ",    "static ",
    "local ",  "private ", "public ", "protected ",  "abstract ", "final ",
    "unsafe ", "inline ",  "extern ", "override ",   "virtual ",
};

const GuessKey = struct { word: []const u8, kind: DefKind };

/// The keywords that start a declaration, in match order (`impl` is a type).
const GUESS_KEYS = [_]GuessKey{
    .{ .word = "func", .kind = .function },  .{ .word = "def", .kind = .function },
    .{ .word = "fn", .kind = .function },    .{ .word = "function", .kind = .function },
    .{ .word = "class", .kind = .class },    .{ .word = "struct", .kind = .@"struct" },
    .{ .word = "enum", .kind = .@"enum" },   .{ .word = "union", .kind = .@"union" },
    .{ .word = "trait", .kind = .type },     .{ .word = "impl", .kind = .type },
    .{ .word = "interface", .kind = .type }, .{ .word = "type", .kind = .type },
    .{ .word = "module", .kind = .module },  .{ .word = "proc", .kind = .procedure },
    .{ .word = "sub", .kind = .function },
};

/// The first words of a statement that looks like a call with a body.
const GUESS_STATEMENTS = [_][]const u8{
    "if",    "for",  "while", "switch",  "return", "else", "elif",  "with",
    "match", "case", "when",  "foreach", "defer",  "try",  "catch", "do",
};

/// The names before `(` that are not declarations.
const GUESS_NOT_NAMES = [_][]const u8{
    "if",    "for",   "while",  "switch", "catch", "return",  "else",   "do",
    "case",  "when",  "elif",   "with",   "match", "foreach", "sizeof", "assert",
    "defer", "print", "printf", "await",  "throw", "new",     "delete", "not",
    "and",   "or",    "in",
};

/// The words that end the text before a call, not a return type.
const GUESS_NOT_TYPES = [_][]const u8{ "return", "else", "await", "new", "throw", "case", "yield" };

/// The comment and attribute starts of the lines above a guessed definition: its doc.
const GUESS_DOC_STARTS = [_][]const u8{ "//", "#", "--", ";", "@" };

/// Line-based guesses for a file no grammar and no syntax of this finder reads: each line
/// that starts like a declaration in the common languages, its end by braces or indentation,
/// and the comment lines right above it as its doc.
pub fn guess_defs(arena: Allocator, data: []const u8) Allocator.Error![]const Def {
    const lines = try split_lines(arena, data);
    var out: std.ArrayList(Def) = .empty;
    for (lines, 1..) |line, number| {
        const found = guess_decl(line) orelse continue;
        const last = @max(guess_end(lines, number), number);
        var first = number;
        while (first > 1) : (first -= 1) {
            const above = std.mem.trimStart(u8, lines[first - 2], " \t");
            if (!starts_any(above, &GUESS_DOC_STARTS)) break;
        }
        const head = trim_space(line);
        const open = std.mem.endsWith(u8, head, "{");
        const without_brace = if (open) head[0 .. head.len - 1] else head;
        try out.append(arena, .{
            .name = found.name,
            .kind = found.kind,
            .first = @intCast(number),
            .last = @intCast(last),
            .doc = @intCast(number - first),
            .signature = try guess_squash(arena, without_brace),
        });
    }
    return out.items;
}

/// The declaration a line starts, if it starts like one; a name that is not UTF-8 is none.
fn guess_decl(line: []const u8) ?Found {
    const found = guess_decl_raw(line) orelse return null;
    if (!std.unicode.utf8ValidateSlice(found.name)) return null;
    return found;
}

fn guess_decl_raw(line: []const u8) ?Found {
    var t = trim_space(line);
    // Attributes and decorators before a declaration on the same line.
    for (0..line.len) |_| {
        if (t.len <= 1 or t[0] != '@') break;
        var j: usize = 1;
        while (j < t.len and (is_guess_ident_byte(t[j]) or t[j] == '.')) j += 1;
        if (j < t.len and t[j] == '(') {
            var depth: usize = 0;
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
        t = std.mem.trimStart(u8, t[j..], SPACES);
    }
    if (t.len == 0 or t[0] == '}' or t[0] == ')' or t[0] == '@') return null;
    if (t[0] == '#' and !std.mem.startsWith(u8, t, "#force")) return null;
    if (starts_any(t, &.{ "//", "/*", "*", "--" })) return null;
    if (guess_double_colon(t)) |found| return found;
    // A global with a body, `NAME := T{` or `NAME: T = {`, at column 0 only.
    if (line[0] != ' ' and line[0] != '\t' and std.mem.endsWith(u8, t, "{")) {
        if (std.mem.findScalar(u8, t, ':')) |colon| {
            const name = trim_space(t[0..colon]);
            if (colon > 0 and is_guess_ident(name)) {
                if (std.mem.findScalar(u8, t[colon + 1 ..], '=')) |offset| {
                    const eq = colon + 1 + offset;
                    if (eq + 1 >= t.len or (t[eq + 1] != '=' and t[eq + 1] != '>'))
                        return .{ .name = name, .kind = .variable };
                }
            }
        }
    }
    const w = guess_strip_modifiers(t);
    if (guess_keyword(t, w)) |keyword| return keyword.found;
    for ([_][]const u8{ "const ", "let ", "var " }) |word| {
        if (!std.mem.startsWith(u8, w, word)) continue;
        const rest = std.mem.trimStart(u8, w[word.len..], SPACES);
        const name = guess_ident_prefix(rest);
        const after = std.mem.trimStart(u8, rest[name.len..], SPACES);
        if (name.len > 0 and std.mem.startsWith(u8, after, "=") and
            (std.mem.find(u8, after, "=>") != null or std.mem.find(u8, after, "function") != null))
            return .{ .name = name, .kind = .function };
        return null;
    }
    if (std.mem.find(u8, w, "= function")) |eq| {
        if (eq > 0) {
            const before = w[0..eq];
            const lhs = trim_space(if (std.mem.startsWith(u8, before, "local "))
                before["local ".len..]
            else
                before);
            if (is_guess_dotted(lhs)) return .{ .name = lhs, .kind = .function };
        }
    }
    return guess_c_like(line, w);
}

/// `name :: proc`, `name :: struct`, a constant: the declarations with a double colon.
fn guess_double_colon(t: []const u8) ?Found {
    const at = std.mem.find(u8, t, "::") orelse return null;
    const name = trim_space(t[0..at]);
    if (at == 0 or !is_guess_ident(name)) return null;
    var rest = trim_space(t[at + 2 ..]);
    for (0..t.len) |_| {
        if (!std.mem.startsWith(u8, rest, "#")) break;
        const space = std.mem.findScalar(u8, rest, ' ') orelse break;
        rest = std.mem.trimStart(u8, rest[space..], SPACES);
    }
    const Prefix = struct { word: []const u8, kind: DefKind };
    const prefixes = [_]Prefix{
        .{ .word = "proc", .kind = .procedure }, .{ .word = "struct", .kind = .@"struct" },
        .{ .word = "enum", .kind = .@"enum" },   .{ .word = "union", .kind = .@"union" },
        .{ .word = "distinct", .kind = .type },  .{ .word = "bit_set", .kind = .type },
        .{ .word = "bit_field", .kind = .type },
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, rest, prefix.word))
            return .{ .name = name, .kind = prefix.kind };
    }
    return .{ .name = name, .kind = .constant };
}

fn guess_strip_modifiers(t: []const u8) []const u8 {
    var w = t;
    for (0..t.len) |_| {
        var changed = false;
        for (GUESS_MODIFIERS) |modifier| {
            if (std.mem.startsWith(u8, w, modifier)) {
                w = std.mem.trimStart(u8, w[modifier.len..], SPACES);
                changed = true;
            }
        }
        if (!changed) break;
    }
    return w;
}

/// A keyword declaration (`func`, `class`, `impl X for Y`); `none` when the line starts with
/// a keyword but names nothing.
const Keyword = struct { found: ?Found };

fn guess_keyword(t: []const u8, w: []const u8) ?Keyword {
    for (GUESS_KEYS) |key| {
        if (!std.mem.startsWith(u8, w, key.word) or w.len == key.word.len) continue;
        const next = w[key.word.len];
        if (next != ' ' and next != '\t' and next != '(' and next != '<') continue;
        var rest = std.mem.trimStart(u8, w[key.word.len..], SPACES);
        var kind = key.kind;
        if (std.mem.eql(u8, key.word, "func") and std.mem.startsWith(u8, rest, "(")) {
            // A Go method: func (r *T) Name(
            const close = std.mem.findScalar(u8, rest, ')') orelse return .{ .found = null };
            rest = std.mem.trimStart(u8, rest[close + 1 ..], SPACES);
            kind = .method;
        }
        if (std.mem.eql(u8, key.word, "impl")) {
            if (std.mem.startsWith(u8, rest, "<")) {
                const close = std.mem.findScalar(u8, rest, '>') orelse 0;
                rest = std.mem.trimStart(u8, rest[close + 1 ..], SPACES);
            }
            if (std.mem.find(u8, rest, " for ")) |at|
                rest = std.mem.trimStart(u8, rest[at + " for ".len ..], SPACES);
        }
        const name = guess_ident_prefix(rest);
        if (name.len == 0) return .{ .found = null };
        if (std.mem.eql(u8, key.word, "type") and std.mem.findScalar(u8, t, '{') == null and
            std.mem.find(u8, t, "struct") == null and std.mem.find(u8, t, "interface") == null and
            std.mem.findScalar(u8, t, '=') == null) return .{ .found = null };
        return .{ .found = .{ .name = name, .kind = kind } };
    }
    return null;
}

/// `[type words] name(args) {`: a line with `(` whose head is not a keyword and holds no `=`
/// or `;`; a function at column 0, else a method.
fn guess_c_like(line: []const u8, w: []const u8) ?Found {
    const open = std.mem.findScalar(u8, w, '(') orelse return null;
    if (open == 0 or std.mem.findScalar(u8, w, ';') != null) return null;
    if (std.mem.findScalar(u8, w[0..open], '=') != null) return null;
    if (!std.mem.endsWith(u8, w, "{") and !std.mem.endsWith(u8, w, ")")) return null;
    // A call that takes a callback, it("...", () => {: a call, not a declaration.
    const args = std.mem.trimStart(u8, w[open + 1 ..], SPACES);
    if (args.len > 0 and (args[0] == '"' or args[0] == '\'' or args[0] == '`')) return null;
    const call = w[open..];
    if (std.mem.find(u8, call, "=>") != null or std.mem.find(u8, call, "function(") != null or
        std.mem.find(u8, call, "function (") != null) return null;
    const first_word = w[0 .. std.mem.findAny(u8, w, " (\t") orelse 0];
    if (in_list(first_word, &GUESS_STATEMENTS)) return null;
    const head = std.mem.trimEnd(u8, w[0..open], SPACES);
    var j = head.len;
    while (j > 0 and is_guess_ident_byte(head[j - 1])) j -= 1;
    const name = head[j..];
    if (name.len == 0 or std.ascii.isDigit(name[0])) return null;
    if (in_list(name, &GUESS_NOT_NAMES)) return null;
    if (j == 0) {
        // A call on its own line, not a declaration; `name(args) {` is a method.
        if (!std.mem.endsWith(u8, w, "{")) return null;
    } else {
        const before = std.mem.trimEnd(u8, head[0..j], SPACES);
        if (before.len == 0) return null;
        for ([_][]const u8{ ".", "->", ",", "(" }) |end| {
            if (std.mem.endsWith(u8, before, end)) return null;
        }
        for (GUESS_NOT_TYPES) |word| {
            if (std.mem.endsWith(u8, before, word)) return null;
        }
    }
    const top = line[0] != ' ' and line[0] != '\t';
    return .{ .name = name, .kind = if (top) .function else .method };
}

/// The last line (from 1) of the guessed declaration on line `first`: its closing brace, for a
/// header that ends in `:` the last line indented more than it, else `first`.
pub fn guess_end(lines: []const []const u8, first: usize) usize {
    if (first < 1 or first > lines.len) return first;
    const head = std.mem.trimEnd(u8, lines[first - 1], SPACES);
    const indent = guess_indent(lines[first - 1]);
    var depth = guess_braces(head);
    if (depth > 0 or (depth == 0 and std.mem.endsWith(u8, head, "{"))) {
        for (first..@min(lines.len, first + GUESS_SCAN_MAX)) |index| {
            depth += guess_braces(lines[index]);
            if (depth <= 0) return index + 1;
        }
        return first;
    }
    if (std.mem.endsWith(u8, head, "(") or std.mem.endsWith(u8, head, ",")) {
        // A header over several lines: its body opens later.
        for (first..@min(lines.len, first + GUESS_HEADER_LINES_MAX)) |index| {
            const text = std.mem.trimEnd(u8, lines[index], SPACES);
            if (std.mem.endsWith(u8, text, "{") or std.mem.endsWith(u8, text, ":"))
                return guess_end_from(lines, first, index + 1, indent);
        }
        return first;
    }
    if (std.mem.endsWith(u8, head, ":") or
        (first < lines.len and std.mem.eql(u8, trim_space(lines[first]), "{")))
        return guess_end_from(lines, first, first, indent);
    // A body by indentation that a keyword closes (Lua, Ruby `end`).
    if (first < lines.len) {
        const next = guess_indent(lines[first]);
        if (next > indent and next < GUESS_BLANK_INDENT) {
            var last = first + 1;
            for (first + 1..@min(lines.len, first + GUESS_SCAN_MAX)) |index| {
                const text = trim_space(lines[index]);
                if (text.len == 0) continue;
                if (guess_indent(lines[index]) <= indent) {
                    if (std.mem.eql(u8, text, "end")) last = index + 1;
                    break;
                }
                last = index + 1;
            }
            return last;
        }
    }
    return first;
}

fn guess_end_from(lines: []const []const u8, first: usize, open_line: usize, indent: usize) usize {
    assert(open_line >= first);
    const open = std.mem.trimEnd(u8, lines[open_line - 1], SPACES);
    if (std.mem.endsWith(u8, open, ":")) {
        // A body by indentation.
        var last = open_line;
        for (open_line..@min(lines.len, open_line + GUESS_SCAN_MAX)) |index| {
            if (trim_space(lines[index]).len == 0) continue;
            if (guess_indent(lines[index]) <= indent) break;
            last = index + 1;
        }
        return last;
    }
    var depth: i64 = 0;
    for (first - 1..@min(lines.len, first + GUESS_SCAN_MAX)) |index| {
        depth += guess_braces(lines[index]);
        if (index + 1 >= open_line and depth <= 0) return index + 1;
    }
    return first;
}

/// Braces opened minus braces closed on a line, outside strings, characters and a `//` comment.
fn guess_braces(line: []const u8) i64 {
    var count: i64 = 0;
    var quote: u8 = 0;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        const c = line[index];
        if (quote != 0) {
            if (c == '\\') {
                index += 1;
            } else if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '`' => quote = c,
            // A character literal, not a Rust lifetime.
            '\'' => if (index + 2 < line.len and
                (line[index + 2] == '\'' or line[index + 1] == '\\'))
            {
                quote = c;
            },
            '/' => if (index + 1 < line.len and line[index + 1] == '/') return count,
            '{' => count += 1,
            '}' => count -= 1,
            else => {},
        }
    }
    return count;
}

/// The columns before a line's text (a tab is GUESS_TAB_WIDTH); a blank line: GUESS_BLANK_INDENT.
fn guess_indent(line: []const u8) usize {
    var count: usize = 0;
    for (line) |c| switch (c) {
        ' ' => count += 1,
        '\t' => count += GUESS_TAB_WIDTH,
        else => return count,
    };
    return GUESS_BLANK_INDENT;
}

fn is_guess_ident_byte(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c) or c >= 0x80;
}

fn is_guess_ident(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!is_guess_ident_byte(c)) return false;
    }
    return true;
}

fn is_guess_dotted(text: []const u8) bool {
    if (text.len == 0 or text[0] == '.' or text[text.len - 1] == '.') return false;
    for (text) |c| {
        if (!is_guess_ident_byte(c) and c != '.') return false;
    }
    return true;
}

/// The identifier at the start of `text`, with `.` and `::` parts, without a last `.` or `:`.
fn guess_ident_prefix(text: []const u8) []const u8 {
    var j: usize = 0;
    while (j < text.len) : (j += 1) {
        const c = text[j];
        if (is_guess_ident_byte(c) or c == '.') continue;
        if (c == ':' and j > 0 and j + 1 < text.len and is_guess_ident_byte(text[j + 1])) continue;
        break;
    }
    return std.mem.trimEnd(u8, text[0..j], ".:");
}

fn in_list(word: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, word, item)) return true;
    }
    return false;
}

const SPACES = " \t\r\n\x0b\x0c";

fn trim_space(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, SPACES);
}

/// `text` on one line: each run of blanks as one space, trimmed, cut at
/// GUESS_SIGNATURE_BYTES_MAX bytes on a character boundary with "…".
fn guess_squash(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, @min(text.len, GUESS_SIGNATURE_BYTES_MAX) + 4);
    var space = false;
    for (trim_space(text)) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            space = true;
            continue;
        }
        if (space) try out.append(arena, ' ');
        space = false;
        if (out.items.len >= GUESS_SIGNATURE_BYTES_MAX) {
            while (out.items.len > 0 and out.items[out.items.len - 1] & 0xC0 == 0x80) _ = out.pop();
            try out.appendSlice(arena, "…");
            break;
        }
        try out.append(arena, c);
    }
    return out.items;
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
    try std.testing.expectEqual(DefKind.section, m[2].kind);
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

test "line finder: guesses for a file of any language, with docs, ends and signatures" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const g = try guess_defs(
        arena,
        "// m\n\n// Doc.\nfunc main() {\n\trun()\n}\n\nfunc run() {\n}\n" ++
            "class A:\n    def b(self):\n        pass\nx :: proc() {\n}\nrun()\n",
    );
    try std.testing.expectEqual(@as(usize, 5), g.len);
    try std.testing.expectEqualStrings("main", g[0].name);
    try std.testing.expectEqual(DefKind.function, g[0].kind);
    try std.testing.expectEqual(@as(u32, 4), g[0].first);
    try std.testing.expectEqual(@as(u32, 6), g[0].last);
    try std.testing.expectEqual(@as(u32, 1), g[0].doc);
    try std.testing.expectEqualStrings("func main()", g[0].signature);
    try std.testing.expectEqual(@as(u32, 9), g[1].last);
    try std.testing.expectEqual(DefKind.class, g[2].kind);
    try std.testing.expectEqual(@as(u32, 12), g[2].last);
    try std.testing.expectEqualStrings("b", g[3].name);
    try std.testing.expectEqual(DefKind.procedure, g[4].kind);
    try std.testing.expectEqual(@as(u32, 14), g[4].last);
}
