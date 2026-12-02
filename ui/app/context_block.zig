//! The context block that a sent prompt carries after its prose (`mention.zig` Tokens.expand):
//! a table of the chips (ref, label, bytes and the byte offsets of the markers in the prose),
//! then each chip's text after its "ref n" line. The user bubble hides a valid block and draws
//! its "[Context #n]" markers as chips. The format and its checks follow the reference parser
//! (src/gui/app_context_tokens.odin:122-256 at a0301b53d): text that is not a whole, valid block
//! stays visible.

const std = @import("std");
const mention = @import("mention.zig");
const assert = std.debug.assert;

pub const REFS_MAX = mention.TOKENS_MAX;
/// The markers of one block; a block with more stays visible text.
pub const MARKS_MAX = 256;
const TABLE = "]{ref,label,bytes,at}:";
const MARKER_BYTES_MAX = "[Context #]".len + 3;

pub const Ref = struct {
    /// The label cell as written: bare, or quoted with JSON escapes (`cell_text` reads it).
    label: []const u8 = "",
    /// The path cell of a diff or a file, or empty.
    path: []const u8 = "",
};

pub const Mark = struct {
    start: u32,
    end: u32,
    ref: u8,
};

pub const Block = struct {
    /// The prose is `text[0..start]`.
    start: u32,
    ref_count: u8 = 0,
    mark_count: u16 = 0,
    refs: [REFS_MAX]Ref = undefined,
    /// In prose order.
    marks: [MARKS_MAX]Mark = undefined,

    /// The markers that lie whole in `text[lo..hi]`.
    pub fn marks_in(block: *const Block, lo: usize, hi: usize) []const Mark {
        const all = block.marks[0..block.mark_count];
        var first: usize = 0;
        while (first < all.len and all[first].start < lo) first += 1;
        var last = first;
        while (last < all.len and all[last].end <= hi) last += 1;
        return all[first..last];
    }
};

/// The prose of a sent prompt: the text before a valid block, else the whole text.
pub fn prose(text: []const u8) []const u8 {
    const block = find(text) orelse return text;
    return text[0..block.start];
}

/// The first valid block of `text`. Marker-like prose without a valid block is never read.
pub fn find(text: []const u8) ?Block {
    if (text.len > std.math.maxInt(u32)) return null;
    var from: usize = 0;
    // Each pass passes one header.
    for (0..text.len) |_| {
        const start = std.mem.findPos(u8, text, from, mention.CONTEXT_HEADER) orelse return null;
        from = start + mention.CONTEXT_HEADER.len;
        if (parse(text, start, from)) |block| return block;
    }
    return null;
}

/// The text of a label cell in `buffer`; null: a bad escape or a text longer than the buffer.
pub fn cell_text(cell: []const u8, buffer: []u8) ?[]const u8 {
    if (cell.len < 2 or cell[0] != '"') {
        if (cell.len > buffer.len) return null;
        @memcpy(buffer[0..cell.len], cell);
        return buffer[0..cell.len];
    }
    if (cell[cell.len - 1] != '"') return null;
    const inner = cell[1 .. cell.len - 1];
    var len: usize = 0;
    var at: usize = 0;
    while (at < inner.len) {
        var byte = inner[at];
        at += 1;
        if (byte == '\\') {
            if (at >= inner.len) return null;
            const escape = inner[at];
            at += 1;
            byte = switch (escape) {
                '\\', '"', '/' => escape,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => {
                    if (at + 4 > inner.len) return null;
                    const code = std.fmt.parseInt(u16, inner[at..][0..4], 16) catch return null;
                    at += 4;
                    var utf8: [4]u8 = undefined;
                    const count = std.unicode.utf8Encode(code, &utf8) catch return null;
                    if (len + count > buffer.len) return null;
                    @memcpy(buffer[len..][0..count], utf8[0..count]);
                    len += count;
                    continue;
                },
                else => return null,
            };
        }
        if (len >= buffer.len) return null;
        buffer[len] = byte;
        len += 1;
    }
    return buffer[0..len];
}

const Cell = struct { cell: []const u8, rest: []const u8 };

/// The cell at the start of `text` and the rest after it; a bare cell runs to the first byte
/// of `stops`.
fn cell_read(text: []const u8, stops: []const u8) ?Cell {
    if (text.len == 0 or text[0] != '"') {
        const end = std.mem.findAny(u8, text, stops) orelse text.len;
        return .{ .cell = text[0..end], .rest = text[end..] };
    }
    var at: usize = 1;
    while (at < text.len) : (at += 1) {
        if (text[at] == '\\') {
            at += 1;
            continue;
        }
        if (text[at] == '"') return .{ .cell = text[0 .. at + 1], .rest = text[at + 1 ..] };
    }
    return null;
}

/// The line at `next.*` without its '\n'; `next.*` moves past it.
fn line_take(text: []const u8, next: *usize) ?[]const u8 {
    if (next.* >= text.len) return null;
    const end = std.mem.findScalarPos(u8, text, next.*, '\n') orelse return null;
    const line = text[next.*..end];
    next.* = end + 1;
    return line;
}

/// The block whose header starts at `start` and ends at `at`; it must run to the end of `text`.
fn parse(text: []const u8, start: usize, at: usize) ?Block {
    assert(start < at and at <= text.len);
    var block: Block = .{ .start = @intCast(start) };
    var next = at;
    const head = line_take(text, &next) orelse return null;
    if (!std.mem.startsWith(u8, head, "context[")) return null;
    if (!std.mem.endsWith(u8, head, TABLE)) return null;
    if (head.len < "context[".len + TABLE.len) return null;
    const count_text = head["context[".len .. head.len - TABLE.len];
    const count = std.fmt.parseInt(u8, count_text, 10) catch return null;
    if (count < 1 or count > REFS_MAX) return null;
    var bytes: [REFS_MAX]u32 = undefined;
    for (0..count) |index| {
        const line = line_take(text, &next) orelse return null;
        if (!std.mem.startsWith(u8, line, "  ")) return null;
        const id_end = std.mem.findScalar(u8, line[2..], ',') orelse return null;
        const id = std.fmt.parseInt(u32, line[2..][0..id_end], 10) catch return null;
        if (id != index + 1) return null;
        const label = cell_read(line[2 + id_end + 1 ..], ",") orelse return null;
        var label_buffer: [mention.LABEL_BYTES_MAX]u8 = undefined;
        if (cell_text(label.cell, &label_buffer) == null) return null;
        if (!std.mem.startsWith(u8, label.rest, ",")) return null;
        const after = label.rest[1..];
        const bytes_end = std.mem.findScalar(u8, after, ',') orelse return null;
        bytes[index] = std.fmt.parseInt(u32, after[0..bytes_end], 10) catch return null;
        var marker_buffer: [MARKER_BYTES_MAX]u8 = undefined;
        const marker = std.mem.print(&marker_buffer, "[Context #{d}]", .{id}) catch unreachable;
        var positions = std.mem.splitScalar(u8, after[bytes_end + 1 ..], ' ');
        while (positions.next()) |position| {
            const mark = std.fmt.parseInt(u32, position, 10) catch return null;
            if (@as(usize, mark) + marker.len > start) return null;
            if (!std.mem.eql(u8, text[mark..][0..marker.len], marker)) return null;
            if (block.mark_count == MARKS_MAX) return null;
            block.marks[block.mark_count] = .{
                .start = mark,
                .end = mark + @as(u32, @intCast(marker.len)),
                .ref = @intCast(index),
            };
            block.mark_count += 1;
        }
        block.refs[index] = .{ .label = label.cell };
    }
    block.ref_count = count;
    for (block.refs[0..count], bytes[0..count], 1..) |*ref, size, id| {
        var prefix_buffer: [16]u8 = undefined;
        const prefix = std.mem.print(&prefix_buffer, "ref {d} ", .{id}) catch unreachable;
        const line = line_take(text, &next) orelse return null;
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        if (!std.mem.endsWith(u8, line, ":") or line.len < prefix.len + 1) return null;
        const tag = line[prefix.len .. line.len - 1];
        if (std.mem.findScalar(u8, tag, ' ')) |space| {
            ref.path = (cell_read(tag[space + 1 ..], " ") orelse return null).cell;
        }
        if (size >= text.len - next or text[next + size] != '\n') return null;
        next += size + 1;
    }
    if (next != text.len) return null;
    const marks = block.marks[0..block.mark_count];
    std.mem.sort(Mark, marks, {}, mark_less);
    for (marks[0..marks.len -| 1], marks[@min(1, marks.len)..]) |before, after| {
        if (after.start < before.end) return null;
    }
    return block;
}

fn mark_less(_: void, a: Mark, b: Mark) bool {
    return a.start < b.start;
}
