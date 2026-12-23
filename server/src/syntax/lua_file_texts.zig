//! The long strings of a codemode script that hold text of a file: `replace`, `before`, `after`
//! and `content` of an `edit` or `write` call, each with the literal path of its call. The search
//! reads tokens, not a tree, so a script that still streams gives the strings it has complete.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Lexer = @import("../lua/lexer.zig");

/// The text `[start, end)` of the script, inside the marks of its string.
pub const FileText = struct { start: u32, end: u32, path: []const u8 };

/// The texts found at most in one script; the strings after them keep the string color.
pub const TEXTS_MAX: u32 = 256;
/// The tables open at once at most; the search ends at a deeper one.
const DEPTH_MAX: u32 = 32;

const Word = enum { edit, write, path, replace, before, after, content, other };

const Token = union(enum) {
    word: Word,
    open,
    close,
    paren,
    equals,
    separator,
    /// `.` or `:`: the word after it is a field or a method.
    member,
    short: ByteRange,
    long: ByteRange,
    other,
};

const ByteRange = struct { start: u32, end: u32 };

const Path = union(enum) { none, computed, literal: []const u8 };

const Found = struct { range: ByteRange, path: Path = .none };

/// One open table. A field has its value only when a separator or the end of the table follows
/// one string: `path="a" .. x` is computed.
const Table = struct {
    /// The table is the argument of an edit or a write call.
    opens_call: bool,
    /// The table is that argument or a part of it.
    in_call: bool,
    path: Path = .none,
    /// The first of the texts that are found in this table.
    texts_start: u32,
    state: State = .item,

    const State = union(enum) {
        item,
        key: Word,
        value: Word,
        path: []const u8,
        text: ByteRange,
        rest,
    };
};

/// The texts of script `code`, in byte order; the paths point into `code`.
pub fn find(arena: Allocator, code: []const u8) Allocator.Error![]const FileText {
    assert(code.len <= std.math.maxInt(u32));
    var found_buffer: [TEXTS_MAX]Found = undefined;
    var found: std.ArrayList(Found) = .initBuffer(&found_buffer);
    var table_buffer: [DEPTH_MAX]Table = undefined;
    var tables: std.ArrayList(Table) = .initBuffer(&table_buffer);
    var tokens: Tokens = .{ .code = code };
    // The words before a table name its call: `edit{` and `edit({`.
    var is_call = false;
    var after_member = false;
    while (tokens.next()) |token| {
        const names_call = switch (token) {
            .word => |word| !after_member and (word == .edit or word == .write),
            .paren => is_call,
            else => false,
        };
        const opens_call = is_call;
        is_call = names_call;
        after_member = token == .member;
        if (token == .open) {
            if (tables.items.len == DEPTH_MAX) break;
            var in_call = opens_call;
            if (tables.items.len > 0) {
                const outer = &tables.items[tables.items.len - 1];
                const is_field = outer.state == .item or outer.state == .value;
                if (outer.in_call and is_field) in_call = true;
                outer.state = .rest;
            }
            tables.appendAssumeCapacity(.{
                .opens_call = opens_call,
                .in_call = in_call,
                .texts_start = @intCast(found.items.len),
            });
            continue;
        }
        if (tables.items.len == 0) continue;
        const table = &tables.items[tables.items.len - 1];
        switch (token) {
            .separator, .close => {
                if (table.state == .path) table.path = .{ .literal = table.state.path };
                if (table.state == .text and !keep_text(table, &found)) break;
                table.state = .item;
                if (token == .close) {
                    const closed = tables.pop() orelse unreachable;
                    settle(closed, found.items);
                }
            },
            else => step(table, token, code),
        }
    }
    // The tables that the script did not close yet, from the inner one.
    if (tables.items.len > 0) {
        const table = &tables.items[tables.items.len - 1];
        if (table.state == .text) _ = keep_text(table, &found);
    }
    while (tables.pop()) |table| settle(table, found.items);
    var out: std.ArrayList(FileText) = .empty;
    try out.ensureTotalCapacityPrecise(arena, found.items.len);
    for (found.items) |text| switch (text.path) {
        .literal => |path| out.appendAssumeCapacity(.{
            .start = text.range.start,
            .end = text.range.end,
            .path = path,
        }),
        .none, .computed => {},
    };
    return out.items;
}

/// Moves the state of `table` over a token that is not a table, a separator or an end.
fn step(table: *Table, token: Token, code: []const u8) void {
    const state = table.state;
    table.state = .rest;
    switch (state) {
        .item => if (token == .word) {
            table.state = .{ .key = token.word };
        },
        .key => |word| if (token == .equals) {
            table.state = .{ .value = word };
            if (word == .path) table.path = .computed;
        },
        .value => |word| switch (word) {
            .path => switch (token) {
                .short, .long => |range| {
                    const path = code[range.start..range.end];
                    // An escape makes the path differ from its bytes.
                    if (token == .long or std.mem.findScalar(u8, path, '\\') == null) {
                        table.state = .{ .path = path };
                    }
                },
                else => {},
            },
            .replace, .before, .after, .content => if (token == .long) {
                table.state = .{ .text = token.long };
            },
            .edit, .write, .other => {},
        },
        .path, .text, .rest => {},
    }
}

/// Keeps the text that `table` has just read; false: the texts are full.
fn keep_text(table: *const Table, found: *std.ArrayList(Found)) bool {
    if (!table.in_call) return true;
    found.appendBounded(.{ .range = table.state.text }) catch return false;
    return true;
}

/// Gives the texts of a closed table its path. With no path they wait for the table around it,
/// and those of a whole call have none.
fn settle(table: Table, found: []Found) void {
    const path: Path = if (table.path == .none and table.opens_call) .computed else table.path;
    for (found[table.texts_start..]) |*text| {
        if (text.path == .none) text.path = path;
    }
}

const Tokens = struct {
    code: []const u8,
    position: usize = 0,

    /// The next token; null: the end of the script, or a string or a comment with no end.
    fn next(tokens: *Tokens) ?Token {
        const code = tokens.code;
        while (tokens.position < code.len) {
            const start = tokens.position;
            tokens.position += 1;
            switch (code[start]) {
                ' ', '\t', '\r', '\n' => {},
                '{' => return .open,
                '}' => return .close,
                '(' => return .paren,
                ',', ';' => return .separator,
                '-' => {
                    if (tokens.position == code.len or code[tokens.position] != '-') return .other;
                    tokens.position += 1;
                    if (Lexer.scan_long_open(code, tokens.position)) |open| {
                        tokens.position = Lexer.skip_long_close(code, open) orelse return null;
                    } else {
                        tokens.position = std.mem.findScalarPos(
                            u8,
                            code,
                            tokens.position,
                            '\n',
                        ) orelse return null;
                    }
                },
                '=', '<', '>', '~' => |byte| {
                    if (tokens.position < code.len and code[tokens.position] == '=') {
                        tokens.position += 1;
                        return .other;
                    }
                    return if (byte == '=') .equals else .other;
                },
                '.', ':' => |byte| {
                    while (tokens.position < code.len and code[tokens.position] == byte) {
                        tokens.position += 1;
                    }
                    return if (tokens.position - start == 1) .member else .other;
                },
                '"', '\'' => |quote| return tokens.short_string(quote),
                '[' => return tokens.long_string(start),
                'a'...'z', 'A'...'Z', '_' => {
                    tokens.skip_word();
                    const word = code[start..tokens.position];
                    return .{ .word = std.meta.stringToEnum(Word, word) orelse .other };
                },
                '0'...'9' => {
                    tokens.skip_word();
                    return .other;
                },
                else => return .other,
            }
        }
        return null;
    }

    fn skip_word(tokens: *Tokens) void {
        while (tokens.position < tokens.code.len) : (tokens.position += 1) {
            switch (tokens.code[tokens.position]) {
                'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
                else => return,
            }
        }
    }

    fn short_string(tokens: *Tokens, quote: u8) ?Token {
        const start = tokens.position;
        while (tokens.position < tokens.code.len) : (tokens.position += 1) {
            const byte = tokens.code[tokens.position];
            if (byte == '\\') {
                tokens.position += 1;
            } else if (byte == quote) {
                defer tokens.position += 1;
                return .{ .short = .{
                    .start = @intCast(start),
                    .end = @intCast(tokens.position),
                } };
            }
        }
        return null;
    }

    /// The string whose mark can start at `start`: `[[`, `[==[` or `[=tag[`.
    fn long_string(tokens: *Tokens, start: usize) ?Token {
        const code = tokens.code;
        const open = Lexer.scan_long_open(code, start) orelse return .other;
        const end = Lexer.skip_long_close(code, open) orelse return null;
        // The two marks have one length.
        const mark_len = open.body - start;
        assert(end >= open.body + mark_len);
        tokens.position = end;
        return .{ .long = .{
            .start = @intCast(open.body),
            .end = @intCast(end - mark_len),
        } };
    }
};
