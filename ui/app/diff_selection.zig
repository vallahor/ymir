//! The selection belongs to one file. Positions are bytes in the source, not the
//! expanded tabs of the display. Copy never includes the gutter or patch markers.
const std = @import("std");
const ymui = @import("ymui");
const patch = @import("diff_patch.zig");

pub const Position = struct {
    row: u32,
    byte: u32,

    fn before(a: Position, b: Position) bool {
        return a.row < b.row or (a.row == b.row and a.byte < b.byte);
    }
};

pub const Selection = struct {
    file: u32,
    anchor: Position,
    end: Position,
    lines: bool,
    dragging: bool,

    pub fn range(s: Selection, row: u32, len: u32) ?[2]u32 {
        const reverse = s.end.before(s.anchor);
        const lo = if (reverse) s.end else s.anchor;
        const hi = if (reverse) s.anchor else s.end;
        if (row < lo.row or row > hi.row) return null;
        return .{
            if (!s.lines and row == lo.row) lo.byte else 0,
            if (!s.lines and row == hi.row) hi.byte else len,
        };
    }

    pub fn copy(
        s: Selection,
        store: *const patch.Store,
        ctx: *ymui.Context,
    ) ymui.context.Error!void {
        const first = @min(s.anchor.row, s.end.row);
        const last = @max(s.anchor.row, s.end.row);
        var bytes = try ctx.add_text("");
        var started = false;
        for (first..last + 1) |index| {
            const i: u32 = @intCast(index);
            switch (store.row(i).kind) {
                .gap, .note => continue,
                .context, .added, .removed => {},
            }
            const line = store.original(i);
            const r = s.range(i, @intCast(line.len)).?;
            if (started) bytes.len += (try ctx.add_text("\n")).len;
            bytes.len += (try ctx.add_text(line[r[0]..r[1]])).len;
            started = true;
        }
        if (bytes.len > 0) ctx.extras.clipboard = bytes;
    }
};

pub const LineRange = struct {
    first: u32,
    last: u32,
    old: bool,
};

/// Use new line numbers when the selection has any, else the removed lines' old numbers.
pub fn line_range(selection: Selection, store: *const patch.Store) LineRange {
    std.debug.assert(selection.lines);
    const first = @min(selection.anchor.row, selection.end.row);
    const last = @max(selection.anchor.row, selection.end.row);
    var range: LineRange = .{ .first = 0, .last = 0, .old = true };
    for (first..last + 1) |i| {
        const row = store.row(@intCast(i));
        switch (row.kind) {
            .gap, .note => continue,
            .removed => if (!range.old) continue,
            .context, .added => if (range.old) {
                range.first = 0;
                range.old = false;
            },
        }
        if (range.first == 0) range.first = row.number;
        range.last = row.number;
    }
    std.debug.assert(range.first > 0);
    return range;
}

pub fn reference(
    selection: Selection,
    store: *const patch.Store,
    path: []const u8,
    range: LineRange,
    out: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try out.print("<diff-ref file=\"{s}\" lines=\"{s}{d}-{d}\">\n", .{
        path, if (range.old) "old " else "", range.first, range.last,
    });
    const first = @min(selection.anchor.row, selection.end.row);
    const last = @max(selection.anchor.row, selection.end.row);
    for (first..last + 1) |index| {
        const i: u32 = @intCast(index);
        const mark: u8 = switch (store.row(i).kind) {
            .context => ' ',
            .removed => '-',
            .added => '+',
            .note => continue,
            .gap => {
                try out.writeAll("…\n");
                continue;
            },
        };
        try out.print("{c}{s}\n", .{ mark, store.original(i) });
    }
    try out.writeAll("</diff-ref>");
}

/// First source byte at the indicated monospace column. Round a tab to the nearer edge.
pub fn byte_at(source: []const u8, column: u32) u32 {
    var col: u32 = 0;
    for (source, 0..) |c, index| {
        if (c & 0xc0 == 0x80) continue;
        const width: u32 = if (c == '\t') 4 else 1;
        if (column <= col or (width == 4 and column <= col + 2)) return @intCast(index);
        col += width;
    }
    return @intCast(source.len);
}

/// The display has four spaces for each source tab; all other bytes are unchanged.
pub fn display_byte(source: []const u8, byte: u32) u32 {
    return byte + 3 * @as(u32, @intCast(std.mem.count(u8, source[0..byte], "\t")));
}

pub fn word(source: []const u8, byte: u32) [2]u32 {
    if (byte >= source.len) return .{ byte, byte };
    var lo = byte;
    var hi = byte;
    const kind = word_class(source[byte]);
    while (lo > 0 and word_class(source[lo - 1]) == kind) lo -= 1;
    while (hi < source.len and word_class(source[hi]) == kind) hi += 1;
    return .{ lo, hi };
}

fn word_class(byte: u8) enum { name, space, symbol } {
    if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80) return .name;
    return if (std.ascii.isWhitespace(byte)) .space else .symbol;
}
