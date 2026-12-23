//! The fence rule of markdown: which line opens a code block, and which line closes it. The server
//! colors the code blocks and the clients draw them, thus both read a text with this one rule.

const std = @import("std");

/// The mark and the count of a fence line; the text after them starts at `info_start`.
pub const Fence = struct {
    mark: Mark,
    count: u32,
    info_start: u32,

    pub const Mark = enum(u8) { backtick = '`', tilde = '~' };

    /// Three or more backticks or tildes after at most three spaces; an info text may follow.
    pub fn of(line: []const u8) ?Fence {
        var at: u32 = 0;
        while (at < line.len and at < 3 and line[at] == ' ') at += 1;
        if (at == line.len) return null;
        const mark: Mark = switch (line[at]) {
            '`' => .backtick,
            '~' => .tilde,
            else => return null,
        };
        const start = at;
        while (at < line.len and line[at] == @backingInt(mark)) at += 1;
        if (at - start < 3) return null;
        return .{ .mark = mark, .count = at - start, .info_start = at };
    }

    /// The text after the marks of `line`, the line that the fence was read from.
    pub fn info(fence: Fence, line: []const u8) []const u8 {
        return std.mem.trim(u8, line[fence.info_start..], " \t\r");
    }

    /// Whether `line` closes the block that the fence opens: the same mark, at least as many of
    /// them, and no text after them.
    pub fn closed_by(fence: Fence, line: []const u8) bool {
        const found = Fence.of(line) orelse return false;
        return found.mark == fence.mark and found.count >= fence.count and
            found.info(line).len == 0;
    }
};
