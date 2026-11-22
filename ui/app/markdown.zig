//! The markdown subset of the timeline: plain text lines and fenced code blocks. A fence is a
//! line of three or more backticks after at most three spaces; the lines between two fences
//! are code. A block with no closing fence runs to the end of the text. Other markdown shows
//! as plain text.

const std = @import("std");

pub const Kind = enum(u8) { text, code, fence };

/// A line of the text, without its line end.
pub const Line = struct {
    kind: Kind,
    start: u32,
    len: u32,
};

/// The lines of a text, one per `next` call; with `markdown` off every line is `.text`.
pub const Lines = struct {
    text: []const u8,
    markdown: bool = true,
    position: u32 = 0,
    in_code: bool = false,

    pub fn init(text: []const u8, markdown: bool) Lines {
        std.debug.assert(text.len <= std.math.maxInt(u32));
        return .{ .text = text, .markdown = markdown };
    }

    pub fn next(lines: *Lines) ?Line {
        if (lines.position >= lines.text.len) return null;
        const rest = lines.text[lines.position..];
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        var len = end;
        if (len > 0 and rest[len - 1] == '\r') len -= 1;
        const start = lines.position;
        lines.position += @intCast(@min(end + 1, rest.len));
        const line_bytes = rest[0..len];
        var kind: Kind = .text;
        if (lines.markdown) {
            if (is_fence(line_bytes)) {
                kind = .fence;
                lines.in_code = !lines.in_code;
            } else if (lines.in_code) {
                kind = .code;
            }
        }
        return .{ .kind = kind, .start = start, .len = @intCast(len) };
    }

    pub fn bytes(lines: *const Lines, line: Line) []const u8 {
        return lines.text[line.start..][0..line.len];
    }
};

/// Three or more backticks after at most three spaces; an info text may follow.
pub fn is_fence(line: []const u8) bool {
    var index: usize = 0;
    while (index < line.len and index < 3 and line[index] == ' ') index += 1;
    const ticks = line[index..];
    return ticks.len >= 3 and std.mem.startsWith(u8, ticks, "```");
}

/// The longest start of `text` that has at most `bytes_max` bytes and ends on a whole UTF-8
/// sequence.
pub fn clip_utf8(text: []const u8, bytes_max: usize) []const u8 {
    if (text.len <= bytes_max) return text;
    var end = bytes_max;
    // At most three continuation bytes follow a lead byte.
    var steps: u8 = 0;
    while (end > 0 and steps < 4 and text[end] & 0xc0 == 0x80) : (steps += 1) end -= 1;
    return text[0..end];
}

const testing = std.testing;

fn expect_lines(text: []const u8, markdown: bool, expected: []const struct { Kind, []const u8 }) !void {
    var lines: Lines = .init(text, markdown);
    for (expected) |item| {
        const line = lines.next() orelse return error.TestExpectedLine;
        try testing.expectEqual(item[0], line.kind);
        try testing.expectEqualStrings(item[1], lines.bytes(line));
    }
    try testing.expectEqual(@as(?Line, null), lines.next());
}

test "markdown: plain lines; a last line end adds no line; CR LF ends a line" {
    try expect_lines("", true, &.{});
    try expect_lines("a\n", true, &.{.{ .text, "a" }});
    try expect_lines("a\r\n\nb", true, &.{ .{ .text, "a" }, .{ .text, "" }, .{ .text, "b" } });
}

test "markdown: the lines between two fences are code; a fence may have an info text" {
    try expect_lines("x\n```zig\nconst a = 1;\n```\ny", true, &.{
        .{ .text, "x" },
        .{ .fence, "```zig" },
        .{ .code, "const a = 1;" },
        .{ .fence, "```" },
        .{ .text, "y" },
    });
}

test "markdown: a block with no closing fence runs to the end" {
    try expect_lines("```\na\nb", true, &.{ .{ .fence, "```" }, .{ .code, "a" }, .{ .code, "b" } });
}

test "markdown: a fence takes at most three spaces before it and three backticks" {
    try expect_lines("   ```\n    ```\n``", true, &.{ .{ .fence, "   ```" }, .{ .code, "    ```" }, .{ .code, "``" } });
}

test "markdown: with markdown off a fence is text" {
    try expect_lines("```\na", false, &.{ .{ .text, "```" }, .{ .text, "a" } });
}

test "markdown: a clip ends on a whole UTF-8 sequence" {
    try testing.expectEqualStrings("ab", clip_utf8("ab", 5));
    try testing.expectEqualStrings("a", clip_utf8("aé", 2));
    try testing.expectEqualStrings("aé", clip_utf8("aéb", 3));
    try testing.expectEqualStrings("", clip_utf8("✓", 2));
}
