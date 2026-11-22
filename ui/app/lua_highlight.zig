//! The colors of a codemode script: a tokenizer of Lua that knows keywords, strings, comments
//! and numbers, one line at a time. A long string or a long comment (`[[ … ]]`, `--[==[ … ]==]`)
//! goes on to the next lines through `State`. Everything else is plain text: the server has no
//! highlight method on the wire, so the client colors codemode rows only, with this small set.

const std = @import("std");

const assert = std.debug.assert;

pub const TokenKind = enum(u8) { plain, keyword, keyword_control, string, comment, number };

/// A part of a line.
pub const Token = struct {
    kind: TokenKind,
    start: u32,
    len: u32,
};

pub const Long = enum(u2) { none, string, comment };

/// The deepest long bracket level the tokenizer follows; a deeper bracket is plain text.
pub const LEVEL_MAX: u8 = 63;

/// What a line starts inside: nothing, or a long string or comment of a level.
pub const State = packed struct(u8) {
    long: Long = .none,
    level: u6 = 0,
};

/// The keywords; the ones that change the flow (a branch, a loop, a jump) are `keyword_control`.
const KEYWORDS = std.StaticStringMap(TokenKind).initComptime(.{
    .{ "and", .keyword },            .{ "break", .keyword_control },
    .{ "do", .keyword },             .{ "else", .keyword_control },
    .{ "elseif", .keyword_control }, .{ "end", .keyword },
    .{ "false", .keyword },          .{ "for", .keyword_control },
    .{ "function", .keyword },       .{ "goto", .keyword_control },
    .{ "if", .keyword_control },     .{ "in", .keyword },
    .{ "local", .keyword },          .{ "nil", .keyword },
    .{ "not", .keyword },            .{ "or", .keyword },
    .{ "repeat", .keyword_control }, .{ "return", .keyword_control },
    .{ "then", .keyword_control },   .{ "true", .keyword },
    .{ "until", .keyword_control },  .{ "while", .keyword_control },
});

/// The tokens of one line, one per `next` call. Adjacent plain parts come as one token. Each
/// call moves on at least one byte, so a line of n bytes gives at most n tokens.
pub const Lexer = struct {
    line: []const u8,
    position: u32 = 0,
    state: State,

    pub fn init(line: []const u8, state: State) Lexer {
        assert(line.len <= std.math.maxInt(u32));
        return .{ .line = line, .state = state };
    }

    pub fn next(lexer: *Lexer) ?Token {
        var token = lexer.raw() orelse return null;
        if (token.kind != .plain) return token;
        // Join the plain tokens that follow.
        while (lexer.position < lexer.line.len) {
            const saved = lexer.*;
            const following = lexer.raw() orelse break;
            if (following.kind != .plain) {
                lexer.* = saved;
                break;
            }
            token.len += following.len;
        }
        return token;
    }

    fn raw(lexer: *Lexer) ?Token {
        const line = lexer.line;
        const start = lexer.position;
        if (start >= line.len) return null;
        switch (lexer.state.long) {
            .none => {},
            .string, .comment => |long| {
                const kind: TokenKind = if (long == .string) .string else .comment;
                if (long_end(line, start, lexer.state.level)) |end| {
                    lexer.position = end;
                    lexer.state = .{};
                } else {
                    lexer.position = @intCast(line.len);
                }
                return .{ .kind = kind, .start = start, .len = lexer.position - start };
            },
        }
        const byte = line[start];
        if (byte == '-' and start + 1 < line.len and line[start + 1] == '-') {
            lexer.position = @intCast(line.len);
            if (long_open(line, start + 2)) |open| {
                if (long_end(line, open.end, open.level)) |end| {
                    lexer.position = end;
                } else {
                    lexer.state = .{ .long = .comment, .level = open.level };
                }
            }
            return .{ .kind = .comment, .start = start, .len = lexer.position - start };
        }
        if (long_open(line, start)) |open| {
            if (long_end(line, open.end, open.level)) |end| {
                lexer.position = end;
            } else {
                lexer.state = .{ .long = .string, .level = open.level };
                lexer.position = @intCast(line.len);
            }
            return .{ .kind = .string, .start = start, .len = lexer.position - start };
        }
        if (byte == '"' or byte == '\'') {
            var index: usize = start + 1;
            while (index < line.len) : (index += 1) {
                if (line[index] == '\\') {
                    index += 1;
                } else if (line[index] == byte) {
                    index += 1;
                    break;
                }
            }
            lexer.position = @intCast(@min(index, line.len));
            return .{ .kind = .string, .start = start, .len = lexer.position - start };
        }
        if (starts_number(line, start)) {
            var index = start + 1;
            while (index < line.len) : (index += 1) {
                const c = line[index];
                const exponent_sign = (c == '+' or c == '-') and is_exponent(line[index - 1]);
                if (!(std.ascii.isAlphanumeric(c) or c == '.' or exponent_sign)) break;
            }
            lexer.position = index;
            return .{ .kind = .number, .start = start, .len = index - start };
        }
        if (is_name_start(byte)) {
            var index = start + 1;
            while (index < line.len and is_name(line[index])) index += 1;
            lexer.position = index;
            const kind: TokenKind = KEYWORDS.get(line[start..index]) orelse .plain;
            return .{ .kind = kind, .start = start, .len = index - start };
        }
        lexer.position = start + 1;
        return .{ .kind = .plain, .start = start, .len = 1 };
    }
};

/// The state after `line` when it starts in `state`.
pub fn end_state(line: []const u8, state: State) State {
    var lexer: Lexer = .init(line, state);
    while (lexer.next()) |_| {}
    return lexer.state;
}

fn starts_number(line: []const u8, start: u32) bool {
    if (std.ascii.isDigit(line[start])) return true;
    return line[start] == '.' and start + 1 < line.len and std.ascii.isDigit(line[start + 1]);
}

fn is_exponent(byte: u8) bool {
    return switch (byte) {
        'e', 'E', 'p', 'P' => true,
        else => false,
    };
}

fn is_name_start(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn is_name(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

const Open = struct { level: u6, end: u32 };

/// A long bracket at `start` (`[`, `=` signs, `[`): its level and the index after it.
fn long_open(line: []const u8, start: u32) ?Open {
    if (start >= line.len or line[start] != '[') return null;
    var index = start + 1;
    while (index < line.len and line[index] == '=') index += 1;
    if (index >= line.len or line[index] != '[') return null;
    const level = index - start - 1;
    if (level > LEVEL_MAX) return null;
    return .{ .level = @intCast(level), .end = index + 1 };
}

/// The index after the first close bracket of `level` from `start`; null: none on this line.
fn long_end(line: []const u8, start: u32, level: u6) ?u32 {
    var index: usize = start;
    while (std.mem.findScalarPos(u8, line, index, ']')) |close| {
        var equals: u32 = 0;
        var at: usize = close + 1;
        while (at < line.len and line[at] == '=' and equals < level) : (at += 1) equals += 1;
        if (equals == level and at < line.len and line[at] == ']') return @intCast(at + 1);
        index = close + 1;
    }
    return null;
}

const testing = std.testing;

const Expected = struct { TokenKind, []const u8 };

fn expect_tokens(line: []const u8, state: State, expected: []const Expected, after: State) !void {
    var lexer: Lexer = .init(line, state);
    for (expected) |item| {
        const token = lexer.next() orelse return error.TestExpectedToken;
        try testing.expectEqual(item[0], token.kind);
        try testing.expectEqualStrings(item[1], line[token.start..][0..token.len]);
    }
    try testing.expectEqual(@as(?Token, null), lexer.next());
    try testing.expectEqual(after, lexer.state);
}

test "lua highlight: keywords, names, strings, numbers and a line comment" {
    try expect_tokens("local x = \"a\\\"b\" .. 'c' -- note", .{}, &.{
        .{ .keyword, "local" },
        .{ .plain, " x = " },
        .{ .string, "\"a\\\"b\"" },
        .{ .plain, " .. " },
        .{ .string, "'c'" },
        .{ .plain, " " },
        .{ .comment, "-- note" },
    }, .{});
    try expect_tokens("x=0x1F+2.5e-3-.5", .{}, &.{
        .{ .plain, "x=" },
        .{ .number, "0x1F" },
        .{ .plain, "+" },
        .{ .number, "2.5e-3" },
        .{ .plain, "-" },
        .{ .number, ".5" },
    }, .{});
    try expect_tokens("if x then return end", .{}, &.{
        .{ .keyword_control, "if" },
        .{ .plain, " x " },
        .{ .keyword_control, "then" },
        .{ .plain, " " },
        .{ .keyword_control, "return" },
        .{ .plain, " " },
        .{ .keyword, "end" },
    }, .{});
    // A keyword inside a longer name is a name.
    try expect_tokens("ends_with if_x", .{}, &.{.{ .plain, "ends_with if_x" }}, .{});
}

test "lua highlight: a long string and a long comment go on to the next line" {
    const string_2: State = .{ .long = .string, .level = 2 };
    try expect_tokens("s = [==[a", .{}, &.{ .{ .plain, "s = " }, .{ .string, "[==[a" } }, string_2);
    try expect_tokens("b]=]c]==] x", string_2, &.{
        .{ .string, "b]=]c]==]" },
        .{ .plain, " x" },
    }, .{});
    try expect_tokens("--[[ a", .{}, &.{.{ .comment, "--[[ a" }}, .{ .long = .comment });
    try expect_tokens("b ]]", .{ .long = .comment }, &.{.{ .comment, "b ]]" }}, .{});
    try expect_tokens("--[[x]] y", .{}, &.{ .{ .comment, "--[[x]]" }, .{ .plain, " y" } }, .{});
    try expect_tokens("[[a]]", .{}, &.{.{ .string, "[[a]]" }}, .{});
    try testing.expectEqual(State{ .long = .string }, end_state("t = [[", .{}));
    try testing.expectEqual(State{}, end_state("]]", .{ .long = .string }));
}

test "lua highlight: an open short string ends at the line end; a lone bracket is plain" {
    try expect_tokens("\"ab", .{}, &.{.{ .string, "\"ab" }}, .{});
    try expect_tokens("a[1]", .{}, &.{
        .{ .plain, "a[" },
        .{ .number, "1" },
        .{ .plain, "]" },
    }, .{});
    try expect_tokens("\"a\\", .{}, &.{.{ .string, "\"a\\" }}, .{});
}
