//! Decoded command words, redirect operators and here-doc bodies, with source offsets.
const std = @import("std");
const assert = std.debug.assert;
const Error = std.mem.Allocator.Error;

pub const Op = enum {
    word,
    comment,
    newline,
    semicolon,
    case_end,
    and_and,
    or_or,
    pipe,
    pipe_all,
    background,
    open,
    close,
    group_open,
    group_close,
    process_out,
    process_in,
    read,
    write,
    append,
    clobber,
    write_all,
    append_all,
    write_dup,
    read_dup,
    read_write,
    heredoc,
    heredoc_tabs,
    herestring,
    /// A here-doc body up to its terminator line.
    body,
    /// A here-doc body whose delimiter is odd (`<<$(x)`, `<<1`): read as loose commands.
    odd_body,
    /// A here-doc body with no terminator line: the rest of the text, read as loose commands.
    open_body,
};

pub const Token = struct {
    op: Op,
    /// A word with its quotes removed; `$(...)` and backticks stay as written.
    word: []const u8 = "",
    /// A word with no quote or escape (a file descriptor number), or a here-doc body that the
    /// shell expands.
    bare: bool = false,
    dynamic: bool = false,
    /// Only a body token: the offset of its redirect in this source.
    redirect_start: u32 = 0,
    start: u32,
    end: u32,
};

/// The operators of two or three bytes, longest first; another operator is its one byte.
const OPERATORS = [_]struct { text: []const u8, op: Op }{
    .{ .text = "&>>", .op = .append_all },
    .{ .text = "<<<", .op = .herestring },
    .{ .text = "<<-", .op = .heredoc_tabs },
    .{ .text = ";;", .op = .case_end },
    .{ .text = "&&", .op = .and_and },
    .{ .text = "||", .op = .or_or },
    .{ .text = "|&", .op = .pipe_all },
    .{ .text = "&>", .op = .write_all },
    .{ .text = ">>", .op = .append },
    .{ .text = ">&", .op = .write_dup },
    .{ .text = ">|", .op = .clobber },
    .{ .text = ">(", .op = .process_out },
    .{ .text = "<<", .op = .heredoc },
    .{ .text = "<&", .op = .read_dup },
    .{ .text = "<>", .op = .read_write },
    .{ .text = "<(", .op = .process_in },
};

fn operator_at(rest: []const u8) struct { Op, usize } {
    for (OPERATORS) |operator| {
        if (std.mem.startsWith(u8, rest, operator.text)) return .{ operator.op, operator.text.len };
    }
    const op: Op = switch (rest[0]) {
        '\n' => .newline,
        ';' => .semicolon,
        '&' => .background,
        '|' => .pipe,
        '(' => .open,
        ')' => .close,
        '<' => .read,
        '>' => .write,
        else => unreachable,
    };
    return .{ op, 1 };
}

const Heredoc = struct {
    /// The terminator, its quotes removed, and its word as written.
    delimiter: []const u8,
    raw: []const u8,
    redirect_start: u32,
    /// `<<-` strips leading tabs.
    tabs: bool,
    /// A quoted delimiter turns off expansion in the body.
    quoted: bool,
};

fn offset(at: usize) u32 {
    return @intCast(at);
}

/// The tokens of `text`, lenient (any text lexes): here-doc bodies and comments are tokens.
pub fn lex(arena: std.mem.Allocator, text: []const u8) Error![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var pending: std.ArrayList(Heredoc) = .empty;
    var at: usize = 0;
    var steps: usize = 0;
    while (at < text.len) : (steps += 1) {
        // Each step takes at least one byte.
        assert(steps < text.len);
        switch (text[at]) {
            ' ', '\t', '\r' => {
                at += 1;
                continue;
            },
            '\n', ';', '&', '|', '(', ')', '<', '>' => {
                const op, const size = operator_at(text[at..]);
                const end = offset(at + size);
                try tokens.append(arena, .{ .op = op, .start = offset(at), .end = end });
                at += size;
                if (op == .newline and pending.items.len > 0) {
                    at = try heredoc_bodies(arena, text, at, &pending, &tokens);
                }
                continue;
            },
            // A line continuation between words.
            '\\' => if (at + 1 < text.len and text[at + 1] == '\n') {
                at += 2;
                continue;
            },
            '#' => {
                const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
                const span_end = offset(end);
                try tokens.append(arena, .{ .op = .comment, .start = offset(at), .end = span_end });
                at = end;
                continue;
            },
            else => {},
        }
        const start = at;
        var out: std.ArrayList(u8) = .empty;
        var bare = true;
        var dynamic = text[at] == '~';
        while (at < text.len and !ends_word(text[at])) {
            switch (text[at]) {
                '\'' => {
                    bare = false;
                    const close = std.mem.findScalarPos(u8, text, at + 1, '\'') orelse text.len;
                    try out.appendSlice(arena, text[at + 1 .. close]);
                    at = @min(close + 1, text.len);
                },
                '"' => {
                    bare = false;
                    at += 1;
                    while (at < text.len) {
                        const byte = text[at];
                        if (byte == '"') {
                            at += 1;
                            break;
                        }
                        if (byte == '\\' and at + 1 < text.len) {
                            const next = text[at + 1];
                            if (next == '\n') {
                                at += 2;
                            } else if (std.mem.findScalar(u8, "$`\"\\", next) != null) {
                                try out.append(arena, next);
                                at += 2;
                            } else {
                                try out.append(arena, '\\');
                                at += 1;
                            }
                            continue;
                        }
                        if (byte == '$' or byte == '`') {
                            dynamic = true;
                            const end = substitution_end(text, at);
                            try out.appendSlice(arena, text[at..end]);
                            at = end;
                            continue;
                        }
                        try out.append(arena, byte);
                        at += 1;
                    }
                },
                '\\' => {
                    bare = false;
                    if (at + 1 >= text.len) {
                        try out.append(arena, '\\');
                        at += 1;
                    } else if (text[at + 1] == '\n') {
                        at += 2;
                    } else {
                        try out.append(arena, text[at + 1]);
                        at += 2;
                    }
                },
                '$', '`' => {
                    dynamic = true;
                    const end = substitution_end(text, at);
                    try out.appendSlice(arena, text[at..end]);
                    at = end;
                },
                else => |byte| {
                    try out.append(arena, byte);
                    at += 1;
                },
            }
        }
        try tokens.append(arena, .{
            .op = .word,
            .word = out.items,
            .bare = bare,
            .dynamic = dynamic,
            .start = offset(start),
            .end = offset(at),
        });
        const count = tokens.items.len;
        if (count >= 2) switch (tokens.items[count - 2].op) {
            .heredoc, .heredoc_tabs => |op| try pending.append(arena, .{
                .delimiter = out.items,
                .raw = text[start..at],
                .redirect_start = tokens.items[count - 2].start,
                .tabs = op == .heredoc_tabs,
                .quoted = !bare,
            }),
            else => {},
        };
    }
    classify_braces(tokens.items);
    return tokens.items;
}

/// Braces are reserved words, not operators in arguments or redirect targets.
fn classify_braces(tokens: []Token) void {
    var head = true;
    var target = false;
    for (tokens) |*token| switch (token.op) {
        .comment, .body, .odd_body, .open_body => {},
        .word => {
            if (target) {
                target = false;
            } else if (head and token.bare) {
                const Keyword = enum {
                    @"{",
                    @"}",
                    @"!",
                    time,
                    @"if",
                    then,
                    @"else",
                    elif,
                    do,
                    @"while",
                    until,
                };
                if (std.meta.stringToEnum(Keyword, token.word)) |keyword| switch (keyword) {
                    .@"{" => token.op = .group_open,
                    .@"}" => token.op = .group_close,
                    else => {},
                } else head = false;
            } else head = false;
        },
        .read,
        .write,
        .append,
        .clobber,
        .write_all,
        .append_all,
        .write_dup,
        .read_dup,
        .read_write,
        .heredoc,
        .heredoc_tabs,
        .herestring,
        => target = true,
        else => {
            head = true;
            target = false;
        },
    };
}

/// The bodies of the pending here-docs from `text[from..]` (the line after their header), one
/// token each. Returns where lexing goes on: the newline that ends the last terminator line.
fn heredoc_bodies(
    arena: std.mem.Allocator,
    text: []const u8,
    from: usize,
    pending: *std.ArrayList(Heredoc),
    tokens: *std.ArrayList(Token),
) Error!usize {
    defer pending.clearRetainingCapacity();
    var line_start = from;
    var resume_at = from;
    for (pending.items) |heredoc| {
        const start = @min(line_start, text.len);
        while (true) {
            if (line_start >= text.len) {
                try tokens.append(arena, .{
                    .op = .open_body,
                    .start = offset(start),
                    .end = offset(text.len),
                    .bare = !heredoc.quoted,
                    .redirect_start = heredoc.redirect_start,
                });
                return text.len;
            }
            const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
            const line = text[line_start..line_end];
            const trimmed = if (heredoc.tabs) std.mem.trimStart(u8, line, "\t") else line;
            if (std.mem.eql(u8, trimmed, heredoc.delimiter)) {
                const tag = delimiter_tag(heredoc.raw);
                const closed = tag.len > 0 and std.mem.eql(u8, tag, heredoc.delimiter);
                const op: Op = if (closed) .body else .odd_body;
                try tokens.append(arena, .{
                    .op = op,
                    .start = offset(start),
                    .end = offset(line_start),
                    .bare = !heredoc.quoted,
                    .redirect_start = heredoc.redirect_start,
                });
                resume_at = line_end;
                line_start = line_end + 1;
                break;
            }
            line_start = line_end + 1;
        }
    }
    return resume_at;
}

/// Where a word ends: a blank or an operator byte. A carriage return inside a word stays in it.
fn ends_word(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', ';', '&', '|', '(', ')', '<', '>' => true,
        else => false,
    };
}

fn is_word_byte(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphanumeric(byte);
}

/// The terminator a plain delimiter word gives: a quoted word, or a name; empty: none.
fn delimiter_tag(raw: []const u8) []const u8 {
    if (raw.len == 0) return "";
    if (raw[0] == '\'' or raw[0] == '"') {
        const close = std.mem.findScalar(u8, raw[1..], raw[0]) orelse return "";
        return raw[1 .. 1 + close];
    }
    const rest = if (raw[0] == '\\') raw[1..] else raw;
    if (rest.len == 0 or !is_word_byte(rest[0]) or std.ascii.isDigit(rest[0])) return "";
    var end: usize = 0;
    while (end < rest.len and is_word_byte(rest[end])) end += 1;
    return rest[0..end];
}

/// The end of the expansion at `text[at]` (`$(...)`, backticks, `${...}` or `$name`): the
/// index just after it.
pub fn substitution_end(text: []const u8, at: usize) usize {
    assert(text[at] == '$' or text[at] == '`');
    if (text[at] == '`') {
        const close = std.mem.findScalarPos(u8, text, at + 1, '`') orelse return text.len;
        return close + 1;
    }
    if (at + 1 < text.len and (text[at + 1] == '(' or text[at + 1] == '{')) {
        const open = text[at + 1];
        const close: u8 = if (open == '(') ')' else '}';
        var depth: u32 = 1;
        for (text[at + 2 ..], at + 2..) |byte, position| {
            if (byte == open) {
                depth += 1;
            } else if (byte == close) {
                depth -= 1;
                if (depth == 0) return position + 1;
            }
        }
        return text.len;
    }
    // `$` alone or `$name`: the name's bytes are plain.
    return at + 1;
}
