//! The size of a tool's text: at most OUT_MAX bytes and OUT_LINES lines. A longer text keeps
//! its head (CAP_HEAD of the bytes, the same share of the lines) and the rest from its end,
//! because errors and summaries sit at the end of a log; one line between them says what was
//! cut and names the spill file that holds the whole text.

const std = @import("std");
const assert = std.debug.assert;

/// Bytes of one tool's text.
pub const OUT_MAX: u32 = 50 * 1024;
/// Lines of one tool's text.
pub const OUT_LINES: u32 = 2000;
/// Bytes a cut text keeps.
pub const CAP: u32 = OUT_MAX;
/// Of CAP, the bytes a cut text keeps from its head; the rest come from its end.
pub const CAP_HEAD: u32 = CAP / 4;
/// Bytes of one read, whatever its limit.
pub const READ_CAP: u32 = OUT_MAX;

comptime {
    assert(CAP_HEAD == 12800);
}

/// A text as it is kept in memory: whole (`head` and `tail` are the text), or the first and
/// the last bytes of a longer one. A cut keeps at most the bytes that are here: the head and
/// the tail of a longer text need CAP_HEAD and CAP - CAP_HEAD + 1 bytes for a full cut.
pub const Parts = struct {
    head: []const u8,
    tail: []const u8,
    total: u64,
    /// The '\n' bytes of the whole text.
    newlines: u64,

    pub fn of_text(text: []const u8) Parts {
        return .{ .head = text, .tail = text, .total = text.len, .newlines = std.mem.count(
            u8,
            text,
            "\n",
        ) };
    }

    fn tail_start(parts: Parts) u64 {
        return parts.total - parts.tail.len;
    }

    /// The byte at `index` of the whole text; 0 when neither the head nor the tail has it.
    fn at(parts: Parts, index: u64) u8 {
        assert(index < parts.total);
        if (index < parts.head.len) return parts.head[@intCast(index)];
        if (index < parts.tail_start()) return 0;
        return parts.tail[@intCast(index - parts.tail_start())];
    }

    /// The bytes of the whole text from `index` (or from the start of the tail) to its end.
    fn from(parts: Parts, index: u64) []const u8 {
        return parts.tail[@intCast(@max(index, parts.tail_start()) - parts.tail_start())..];
    }

    fn lines(parts: Parts) u64 {
        if (parts.total == 0) return 0;
        const last_newline = parts.tail.len > 0 and parts.tail[parts.tail.len - 1] == '\n';
        return parts.newlines + @intFromBool(!last_newline);
    }
};

/// A cut text: the kept head, the line that says what was cut, the kept end.
pub const Cut = struct {
    head: []const u8,
    note: []const u8,
    tail: []const u8,
};

pub fn over(parts: Parts, max: u32, lines_max: u32) bool {
    return parts.total > max or parts.lines() > lines_max;
}

/// The cut of `parts` to `max` bytes and `lines_max` lines; null: it fits. `head_max` bytes
/// (and their share of the lines) come from the head, the rest from the end; each side ends at
/// a line end when one is near and never inside a UTF-8 sequence. `spill`: the file with the
/// whole text ("": none). `line0`: the lines of that file before this text.
pub fn cut(
    arena: std.mem.Allocator,
    parts: Parts,
    max: u32,
    head_max: u32,
    lines_max: u32,
    spill: []const u8,
    line0: u64,
) error{OutOfMemory}!?Cut {
    if (!over(parts, max, lines_max)) return null;
    assert(head_max <= max);
    assert(parts.head.len <= parts.total and parts.tail.len <= parts.total);
    const tail_max: u64 = max - head_max;
    var head: u64 = @min(head_max, parts.head.len);
    var head_lines: u64 = 0;
    const many = parts.lines() > lines_max;
    if (many) {
        head_lines = @as(u64, lines_max) * head_max / max;
        const end = line_end(parts.head, head_lines);
        if (end < head) head = end;
    } else if (std.mem.findScalarLast(u8, parts.head[0..@intCast(head)], '\n')) |newline| {
        if (newline >= head / 2) head = newline + 1;
    }
    while (head > 0 and head < parts.total and (parts.at(head) & 0xC0) == 0x80) head -= 1;
    var from: u64 = std.math.clamp(
        @max(parts.total -| tail_max, parts.tail_start()),
        head,
        parts.total,
    );
    if (many) {
        const at = parts.total - tail_lines(parts.tail, lines_max - head_lines);
        if (at > from) from = at;
    } else if (from < parts.total and from > 0 and parts.at(from - 1) != '\n') {
        if (std.mem.findScalar(u8, parts.from(from), '\n')) |newline| {
            if (newline < tail_max / 2) from += newline + 1;
        }
    }
    while (from < parts.total and (parts.at(from) & 0xC0) == 0x80) from += 1;
    const first = line0 + 1 + std.mem.count(u8, parts.head[0..@intCast(head)], "\n");
    const last = line0 + 1 + parts.newlines - std.mem.count(u8, parts.from(from -| 1), "\n");
    const kept_head = parts.head[0..@intCast(head)];
    var note: std.Io.Writer.Allocating = .init(arena);
    const writer = &note.writer;
    write_note(writer, kept_head, from - head, first, last, spill) catch return error.OutOfMemory;
    return .{ .head = kept_head, .note = note.written(), .tail = parts.from(from) };
}

fn write_note(
    writer: *std.Io.Writer,
    head: []const u8,
    bytes: u64,
    first: u64,
    last: u64,
    spill: []const u8,
) std.Io.Writer.Error!void {
    if (head.len > 0 and head[head.len - 1] != '\n') try writer.writeByte('\n');
    try writer.writeAll("[… ");
    try write_thousands(writer, bytes);
    try writer.print(" bytes cut (lines {d}–{d})", .{ first, last });
    if (spill.len > 0) try writer.print("; whole output: {s} — read/grep it", .{spill});
    try writer.writeAll("]\n");
}

/// `text` cut to the tool limit, as one text; `text` itself when it fits.
pub fn cap_text(
    arena: std.mem.Allocator,
    text: []const u8,
    spill: []const u8,
) error{OutOfMemory}![]const u8 {
    const parts: Parts = .of_text(text);
    const result = try cut(arena, parts, CAP, CAP_HEAD, OUT_LINES, spill, 0) orelse return text;
    return std.mem.concat(arena, u8, &.{ result.head, result.note, result.tail });
}

/// 41234 as "41,234".
pub fn write_thousands(writer: *std.Io.Writer, value: u64) std.Io.Writer.Error!void {
    var buffer: [24]u8 = undefined;
    const digits = std.mem.print(&buffer, "{d}", .{value}) catch unreachable;
    for (digits, 0..) |digit, index| {
        if (index > 0 and (digits.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

/// The offset after the first `count` lines of `text` (its length when it has fewer).
pub fn line_end(text: []const u8, count: u64) u64 {
    var at: usize = 0;
    var seen: u64 = 0;
    while (seen < count) : (seen += 1) {
        const newline = std.mem.findScalar(u8, text[at..], '\n') orelse return text.len;
        at += newline + 1;
    }
    return at;
}

/// The bytes of the last `count` lines of `text` (a final newline ends the last line); its
/// length when it has fewer.
fn tail_lines(text: []const u8, count: u64) u64 {
    if (count == 0) return 0;
    const end = text.len - @intFromBool(text.len > 0 and text[text.len - 1] == '\n');
    var at = end;
    var seen: u64 = 0;
    while (seen < count) : (seen += 1) {
        const newline = std.mem.findScalarLast(u8, text[0..at], '\n') orelse return text.len;
        at = newline;
    }
    return text.len - at - 1;
}

const testing = std.testing;

test "harness cap: a text that fits is kept whole" {
    try testing.expectEqualStrings("a\nb\n", try cap_text(testing.allocator, "a\nb\n", "/s"));
}

test "harness cap: the byte cap keeps CAP_HEAD from the head and the rest from the end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 1000 lines of 99 bytes and a newline: 100,000 bytes, under the line cap.
    var text: std.ArrayList(u8) = .empty;
    for (0..1000) |n| try text.print(arena, "{d:0>99}\n", .{n});
    const out = try cap_text(arena, text.items, "/tmp/spill.log");
    // The head ends at the last line end in the first 12,800 bytes (128 lines); the end keeps
    // 38,400 bytes from the next line end (384 lines).
    try testing.expect(std.mem.startsWith(u8, out, text.items[0..12800]));
    try testing.expect(std.mem.endsWith(u8, out, text.items[text.items.len - 38400 ..]));
    const note =
        "[… 48,800 bytes cut (lines 129–616); whole output: /tmp/spill.log — read/grep it]\n";
    try testing.expectEqualStrings(note, out[12800..][0..note.len]);
    try testing.expectEqual(@as(usize, 12800 + note.len + 38400), out.len);
}

test "harness cap: the line cap keeps a quarter of OUT_LINES from the head" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 5000 short lines: under the byte cap, over the line cap.
    var text: std.ArrayList(u8) = .empty;
    for (1..5001) |n| try text.print(arena, "{d}\n", .{n});
    try testing.expect(text.items.len < CAP);
    const out = try cap_text(arena, text.items, "");
    try testing.expect(std.mem.startsWith(u8, out, "1\n2\n"));
    try testing.expect(std.mem.find(u8, out, "\n500\n[… ") != null);
    try testing.expect(std.mem.find(u8, out, " bytes cut (lines 501–3500)]\n3501\n") != null);
    try testing.expect(std.mem.endsWith(u8, out, "\n5000\n"));
    try testing.expectEqual(@as(usize, OUT_LINES + 1), std.mem.count(u8, out, "\n"));
}

test "harness cap: a head and a tail of a longer text cut like the whole text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..3000) |n| try text.print(arena, "{d:0>99}\n", .{n});
    const whole = (try cut(arena, .of_text(text.items), CAP, CAP_HEAD, OUT_LINES, "/s", 0)).?;
    const parts: Parts = .{
        .head = text.items[0..CAP],
        .tail = text.items[text.items.len - CAP ..],
        .total = text.items.len,
        .newlines = 3000,
    };
    const split = (try cut(arena, parts, CAP, CAP_HEAD, OUT_LINES, "/s", 0)).?;
    try testing.expectEqualStrings(whole.head, split.head);
    try testing.expectEqualStrings(whole.note, split.note);
    try testing.expectEqualStrings(whole.tail, split.tail);
}
