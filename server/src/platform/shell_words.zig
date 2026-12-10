//! Lightweight shell word splitter and path helpers (`basename`, `is_assignment`, `real_path`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const Op = enum {
    word,
    comment,
    separator,
    write_redirect,
    other_redirect,
};

pub const Token = struct {
    op: Op,
    /// Word with quotes and escapes removed (`$...` / `` `...` `` stay as written).
    word: []const u8 = "",
    /// True when the word contains an unquoted or double-quoted `$` or `` ` `` substitution.
    has_substitution: bool = false,
};

const OPERATORS = [_]struct { text: []const u8, op: Op }{
    .{ .text = "&>>", .op = .write_redirect },
    .{ .text = "<<<", .op = .other_redirect },
    .{ .text = "<<-", .op = .other_redirect },
    .{ .text = ";;&", .op = .separator },
    .{ .text = ";&", .op = .separator },
    .{ .text = ";;", .op = .separator },
    .{ .text = "&&", .op = .separator },
    .{ .text = "||", .op = .separator },
    .{ .text = "|&", .op = .separator },
    .{ .text = "&>", .op = .write_redirect },
    .{ .text = ">>", .op = .write_redirect },
    .{ .text = ">&", .op = .other_redirect },
    .{ .text = ">|", .op = .write_redirect },
    .{ .text = ">(", .op = .other_redirect },
    .{ .text = "<<", .op = .other_redirect },
    .{ .text = "<&", .op = .other_redirect },
    .{ .text = "<>", .op = .write_redirect },
    .{ .text = "<(", .op = .other_redirect },
};

fn operator_at(rest: []const u8) struct { Op, usize } {
    for (OPERATORS) |operator| {
        if (std.mem.startsWith(u8, rest, operator.text)) return .{ operator.op, operator.text.len };
    }
    const op: Op = switch (rest[0]) {
        '\n', ';', '&', '|', '(', ')' => .separator,
        '<' => .other_redirect,
        '>' => .write_redirect,
        else => unreachable,
    };
    return .{ op, 1 };
}

fn ends_word(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', ';', '&', '|', '(', ')', '<', '>' => true,
        else => false,
    };
}

fn has_cmd_sub(expansion: []const u8) bool {
    return std.mem.find(u8, expansion, "$(") != null or
        std.mem.findScalar(u8, expansion, '`') != null;
}

/// Scans past `$(...)`, `${...}`, or `` `...` `` starting at `start` (returns index after it).
fn substitution_end(text: []const u8, start: usize) usize {
    assert(start < text.len);
    if (text[start] == '`') {
        var at = start + 1;
        while (at < text.len) : (at += 1) {
            if (text[at] == '\\' and at + 1 < text.len) {
                at += 1;
                continue;
            }
            if (text[at] == '`') return at + 1;
        }
        return text.len;
    }
    if (start + 1 >= text.len) return start + 1;
    const close: u8 = switch (text[start + 1]) {
        '(' => ')',
        '{' => '}',
        else => return start + 1,
    };
    const open = text[start + 1];
    var depth: usize = 1;
    var at = start + 2;
    while (at < text.len and depth > 0) : (at += 1) {
        if (text[at] == '\\' and at + 1 < text.len) {
            at += 1;
            continue;
        }
        if (text[at] == '\'') {
            at += 1;
            while (at < text.len and text[at] != '\'') at += 1;
            if (at >= text.len) return text.len;
            continue;
        }
        if (text[at] == open) depth += 1 else if (text[at] == close) depth -= 1;
    }
    return at;
}

/// Splits a shell command line into words, separators, and redirects. Lenient: never fails on
/// unclosed quotes or unusual syntax.
pub fn lex(arena: Allocator, text: []const u8) Allocator.Error![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var at: usize = 0;
    var steps: usize = 0;
    while (at < text.len) : (steps += 1) {
        assert(steps < text.len);
        switch (text[at]) {
            ' ', '\t', '\r' => {
                at += 1;
                continue;
            },
            '\n', ';', '&', '|', '(', ')', '<', '>' => {
                const op, const size = operator_at(text[at..]);
                try tokens.append(arena, .{ .op = op });
                at += size;
                continue;
            },
            '\\' => if (at + 1 < text.len and text[at + 1] == '\n') {
                at += 2;
                continue;
            },
            '#' => {
                const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
                try tokens.append(arena, .{ .op = .comment });
                at = end;
                continue;
            },
            else => {},
        }
        var out: std.ArrayList(u8) = .empty;
        var bare = true;
        var has_sub = false;
        while (at < text.len and !ends_word(text[at])) {
            switch (text[at]) {
                '\'' => {
                    bare = false;
                    at += 1;
                    while (at < text.len and text[at] != '\'') : (at += 1) {
                        try out.append(arena, text[at]);
                    }
                    if (at < text.len) at += 1;
                },
                '"' => {
                    bare = false;
                    at += 1;
                    while (at < text.len and text[at] != '"') {
                        const byte = text[at];
                        if (byte == '\\' and at + 1 < text.len) {
                            const next = text[at + 1];
                            if (next == '\n') {
                                at += 2;
                                continue;
                            }
                            if (next == '"' or next == '\\' or next == '$' or next == '`') {
                                try out.append(arena, next);
                                at += 2;
                                continue;
                            }
                            try out.append(arena, '\\');
                            at += 1;
                            continue;
                        }
                        if (byte == '$' or byte == '`') {
                            const end = substitution_end(text, at);
                            if (has_cmd_sub(text[at..end])) has_sub = true;
                            try out.appendSlice(arena, text[at..end]);
                            at = end;
                            continue;
                        }
                        try out.append(arena, byte);
                        at += 1;
                    }
                    if (at < text.len) at += 1;
                },
                '\\' => {
                    if (at + 1 < text.len and text[at + 1] == '\n') {
                        at += 2;
                        continue;
                    }
                    bare = false;
                    if (at + 1 >= text.len) {
                        try out.append(arena, '\\');
                        at += 1;
                    } else {
                        try out.append(arena, text[at + 1]);
                        at += 2;
                    }
                },
                '$', '`' => {
                    const end = substitution_end(text, at);
                    if (has_cmd_sub(text[at..end])) has_sub = true;
                    try out.appendSlice(arena, text[at..end]);
                    at = end;
                },
                else => |byte| {
                    try out.append(arena, byte);
                    at += 1;
                },
            }
        }
        if (bare and out.items.len == 1 and (out.items[0] == '{' or out.items[0] == '}')) {
            try tokens.append(arena, .{ .op = .separator });
        } else {
            try tokens.append(arena, .{
                .op = .word,
                .word = out.items,
                .has_substitution = has_sub,
            });
        }
    }
    return tokens.items;
}

pub fn basename(word: []const u8) []const u8 {
    var start = word.len;
    while (start > 0 and word[start - 1] != '/') start -= 1;
    return word[start..];
}

pub fn is_assignment(word: []const u8) bool {
    const eq = std.mem.findScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    for (word[0..eq]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return !std.ascii.isDigit(word[0]);
}

/// The most hops through dangling links of one real path.
const LINK_HOPS_MAX: u32 = 8;
/// The most parts of a path that the real path walks up.
const PATH_STEPS_MAX: u32 = 4096;

/// The real path of the absolute `path`: the symlinks of its longest existing part resolved, a
/// dangling link followed to where it points (at most `LINK_HOPS_MAX` hops) and the part that
/// does not exist kept as text. A relative path, or one that resolves nowhere, stays as given.
pub fn real_path(arena: Allocator, io: std.Io, path: []const u8) Allocator.Error![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;
    var head = path;
    var rest: []const u8 = "";
    var hops: u32 = 0;
    var steps: u32 = 0;
    while (steps < PATH_STEPS_MAX) : (steps += 1) {
        if (std.Io.Dir.realPathFileAbsoluteAlloc(io, head, arena)) |real| {
            if (rest.len == 0) return real;
            return std.fs.path.join(arena, &.{ real, rest });
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not there: a dangling link or a part to create.
            else => {},
        }
        if (hops < LINK_HOPS_MAX) {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            if (link_target(io, head, &buffer)) |target| {
                const dir = std.fs.path.dirname(head) orelse head;
                head = try std.fs.path.resolveAlloc(arena, &.{ dir, target });
                hops += 1;
                continue;
            }
        }
        const up = std.fs.path.dirname(head) orelse return path;
        const name = std.fs.path.basename(head);
        rest = if (rest.len == 0) name else try std.fs.path.join(arena, &.{ name, rest });
        head = up;
    }
    return path;
}

/// Where the link at the absolute `path` points; null: `path` is no link it can read.
fn link_target(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    const length = std.Io.Dir.readLinkAbsolute(io, path, buffer) catch return null;
    return buffer[0..length];
}

const testing = std.testing;

test "platform shell_words: lex splits quotes, separators, redirects, and substitutions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const toks = try lex(arena, "FOO=1 /usr/bin/git -C '/a b' status && echo \"$(pwd)\" > out.txt");
    try testing.expectEqual(@as(usize, 10), toks.len);
    try testing.expect(is_assignment(toks[0].word));
    try testing.expectEqualStrings("git", basename(toks[1].word));
    try testing.expectEqualStrings("/a b", toks[3].word);
    try testing.expectEqual(Op.separator, toks[5].op);
    try testing.expect(toks[7].has_substitution);
    try testing.expectEqual(Op.write_redirect, toks[8].op);
    try testing.expectEqualStrings("out.txt", toks[9].word);
}

test "platform shell_words: basename and is_assignment" {
    try testing.expectEqualStrings("zig", basename("/usr/local/bin/zig"));
    try testing.expectEqualStrings("zig", basename("zig"));
    try testing.expect(is_assignment("A_1=foo"));
    try testing.expect(!is_assignment("1A=foo"));
    try testing.expect(!is_assignment("=foo"));
    try testing.expect(!is_assignment("plain"));
}
