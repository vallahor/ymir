//! Keep the conservative header check when the input graph does not classify a route.
const std = @import("std");
const Token = @import("shell_tokens.zig").Token;

const ShellWord = enum { sh, bash, zsh, dash, ksh, eval, source };

fn word_byte(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphanumeric(byte);
}

fn names_shell(line: []const u8) bool {
    var at: usize = 0;
    while (at < line.len) {
        if (!word_byte(line[at])) {
            at += 1;
            continue;
        }
        const start = at;
        while (at < line.len and word_byte(line[at])) at += 1;
        if (std.meta.stringToEnum(ShellWord, line[start..at]) != null) return true;
    }
    return false;
}

const Atom = enum { printf, @"%s", bash, cat, grep, @"-V", doc, delimiter, pipe, sequence };

/// Only these complete headers can opt out of the fallback. They cannot turn off a graph edge.
fn data_only(header: []const Token) bool {
    var atoms: [6]Atom = undefined;
    if (header.len > atoms.len) return false;
    for (header, atoms[0..header.len], 0..) |token, *atom, i| {
        atom.* = switch (token.op) {
            .word => if (token.dynamic) return false else if (i > 0 and atoms[i - 1] == .doc)
                .delimiter
            else switch (std.meta.stringToEnum(Atom, token.word) orelse return false) {
                .doc, .delimiter, .pipe, .sequence => return false,
                else => |word| word,
            },
            .pipe => .pipe,
            .semicolon => .sequence,
            .heredoc, .heredoc_tabs => .doc,
            else => return false,
        };
    }
    const data = atoms[0..header.len];
    // printf prints its argument; it does not execute the input body.
    if (std.mem.eql(Atom, data, &.{ .printf, .@"%s", .bash, .doc, .delimiter })) return true;
    // grep matches the word bash, whether it gets the body directly or through cat.
    if (std.mem.eql(Atom, data, &.{ .grep, .bash, .doc, .delimiter })) return true;
    if (std.mem.eql(Atom, data, &.{ .cat, .doc, .delimiter, .pipe, .grep, .bash })) return true;
    // The version command starts after the command with the redirect ends.
    const separate: []const Atom = &.{ .cat, .doc, .delimiter, .sequence, .bash, .@"-V" };
    if (std.mem.eql(Atom, data, separate)) return true;
    // The shell is upstream of the redirect; cat consumes the body.
    return std.mem.eql(Atom, data, &.{ .bash, .pipe, .cat, .doc, .delimiter });
}

/// Union, never subtract: decoded readers and persistent redirects take precedence over
/// the data exceptions. Each header and each byte of its text is visited at most once here.
pub fn mark(text: []const u8, tokens: []const Token, owned: []bool) void {
    var first_token: usize = 0;
    var first_byte: usize = 0;
    var has_doc = false;
    for (tokens, 0..) |token, i| switch (token.op) {
        .heredoc, .heredoc_tabs => has_doc = true,
        .newline => {
            const header = tokens[first_token..i];
            if (has_doc and names_shell(text[first_byte..token.start]) and !data_only(header)) {
                for (header) |op| switch (op.op) {
                    .heredoc, .heredoc_tabs => owned[op.start] = true,
                    else => {},
                };
            }
            has_doc = false;
            first_token = i + 1;
            first_byte = token.end;
        },
        .body, .odd_body, .open_body => {
            first_token = i + 1;
            first_byte = token.end;
        },
        else => {},
    };
}
