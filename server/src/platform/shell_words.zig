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

const HeredocOp = enum { none, heredoc, heredoc_tabs };

const Heredoc = struct {
    delimiter: []const u8,
    /// `<<-` strips leading tabs.
    tabs: bool,
};

const OPERATORS = [_]struct { text: []const u8, op: Op, heredoc: HeredocOp = .none }{
    .{ .text = "&>>", .op = .write_redirect },
    .{ .text = "<<<", .op = .other_redirect },
    .{ .text = "<<-", .op = .other_redirect, .heredoc = .heredoc_tabs },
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
    .{ .text = "<<", .op = .other_redirect, .heredoc = .heredoc },
    .{ .text = "<&", .op = .other_redirect },
    .{ .text = "<>", .op = .write_redirect },
    .{ .text = "<(", .op = .other_redirect },
};

fn operator_at(rest: []const u8) struct { Op, usize, HeredocOp } {
    for (OPERATORS) |operator| {
        if (std.mem.startsWith(u8, rest, operator.text)) {
            return .{ operator.op, operator.text.len, operator.heredoc };
        }
    }
    const op: Op = switch (rest[0]) {
        '\n', ';', '&', '|', '(', ')' => .separator,
        '<' => .other_redirect,
        '>' => .write_redirect,
        else => unreachable,
    };
    return .{ op, 1, .none };
}

/// Skips the bodies of the pending here-docs from `text[from..]` (the line after their header),
/// emitting no word tokens. Returns where lexing goes on: the newline that ends the last
/// terminator line, or `text.len` when an unclosed here-doc runs to EOF.
fn skip_heredoc_bodies(
    text: []const u8,
    from: usize,
    pending: *std.ArrayList(Heredoc),
) usize {
    defer pending.clearRetainingCapacity();
    var line_start = from;
    var resume_at = from;
    for (pending.items) |heredoc| {
        // Each pass consumes a line of the input, or returns at its end.
        while (true) {
            if (line_start >= text.len) return text.len;
            const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
            const line = text[line_start..line_end];
            const trimmed = if (heredoc.tabs) std.mem.trimStart(u8, line, "\t") else line;
            if (std.mem.eql(u8, trimmed, heredoc.delimiter)) {
                resume_at = line_end;
                line_start = line_end + 1;
                break;
            }
            line_start = line_end + 1;
        }
    }
    return resume_at;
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
    var pending: std.ArrayList(Heredoc) = .empty;
    var next_heredoc: HeredocOp = .none;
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
                const is_newline = text[at] == '\n';
                const op, const size, const heredoc_op = operator_at(text[at..]);
                try tokens.append(arena, .{ .op = op });
                at += size;
                next_heredoc = heredoc_op;
                if (is_newline and pending.items.len > 0) {
                    at = skip_heredoc_bodies(text, at, &pending);
                }
                continue;
            },
            '\\' => if (at + 1 < text.len and text[at + 1] == '\n') {
                at += 2;
                continue;
            },
            '#' => {
                const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
                try tokens.append(arena, .{ .op = .comment });
                next_heredoc = .none;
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
        if (next_heredoc != .none) {
            try tokens.append(arena, .{
                .op = .word,
                .word = out.items,
                .has_substitution = has_sub,
            });
            try pending.append(arena, .{
                .delimiter = out.items,
                .tabs = next_heredoc == .heredoc_tabs,
            });
            next_heredoc = .none;
        } else if (bare and out.items.len == 1 and (out.items[0] == '{' or out.items[0] == '}')) {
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

fn expect_words(tokens: []const Token, expected: []const []const u8) !void {
    var count: usize = 0;
    for (tokens) |tok| {
        if (tok.op != .word) continue;
        try testing.expect(count < expected.len);
        try testing.expectEqualStrings(expected[count], tok.word);
        count += 1;
    }
    try testing.expectEqual(expected.len, count);
}

test "platform shell_words: lex skips heredoc bodies without emitting word tokens" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Standard <<EOF heredoc followed by another command.
    try expect_words(
        try lex(arena, "cat <<EOF\nmake test\ngit worktree add /tmp/w\nEOF\necho after"),
        &.{ "cat", "EOF", "echo", "after" },
    );

    // Tab-stripping <<- with quoted delimiter and indented terminator.
    try expect_words(
        try lex(arena, "cat <<-'END'\n\tpytest\n\tEND\npwd"),
        &.{ "cat", "END", "pwd" },
    );

    // Multiple heredocs on one line and unclosed heredoc.
    try expect_words(
        try lex(arena, "cmd <<A <<B && true\nmake\nA\ncargo test\nB\nls"),
        &.{ "cmd", "A", "B", "true", "ls" },
    );

    try expect_words(
        try lex(arena, "cat <<EOF\nmake test\nstill body"),
        &.{ "cat", "EOF" },
    );
}

test "platform shell_words: basename and is_assignment" {
    try testing.expectEqualStrings("zig", basename("/usr/local/bin/zig"));
    try testing.expectEqualStrings("zig", basename("zig"));
    try testing.expect(is_assignment("A_1=foo"));
    try testing.expect(!is_assignment("1A=foo"));
    try testing.expect(!is_assignment("=foo"));
    try testing.expect(!is_assignment("plain"));
}
