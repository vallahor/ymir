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
/// Bytes of one script result for a model with a large context window (`Limits.large`).
pub const LARGE_OUT_MAX: u32 = 96 * 1024;
/// Lines of one script result for a model with a large context window.
pub const LARGE_OUT_LINES: u32 = 3200;
/// Bytes a cut text keeps.
pub const CAP: u32 = OUT_MAX;
/// Of CAP, the bytes a cut text keeps from its head; the rest come from its end.
pub const CAP_HEAD: u32 = CAP / 4;
/// Bytes of one read, whatever its limit.
pub const READ_CAP: u32 = OUT_MAX;

comptime {
    assert(CAP_HEAD == 12800);
    assert(Limits.standard.head_bytes() == CAP_HEAD);
    assert(LARGE_OUT_MAX > OUT_MAX and LARGE_OUT_LINES > OUT_LINES);
}

/// The size limit of one text: a quarter of a cut text comes from its head.
pub const Limits = struct {
    bytes: u32,
    lines: u32,

    pub const standard: Limits = .{ .bytes = CAP, .lines = OUT_LINES };
    pub const large: Limits = .{ .bytes = LARGE_OUT_MAX, .lines = LARGE_OUT_LINES };

    pub fn head_bytes(limits: Limits) u32 {
        return limits.bytes / 4;
    }

    /// Whether `text` is longer than the limit.
    pub fn exceeded_by(limits: Limits, text: []const u8) bool {
        return over(.of_text(text), limits.bytes, limits.lines);
    }
};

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
    return cap_text_to(arena, text, .standard, spill);
}

/// `cap_text` with the limit of the caller.
pub fn cap_text_to(
    arena: std.mem.Allocator,
    text: []const u8,
    limits: Limits,
    spill: []const u8,
) error{OutOfMemory}![]const u8 {
    assert(limits.bytes > 0 and limits.lines > 0);
    const parts: Parts = .of_text(text);
    const head = limits.head_bytes();
    const result = try cut(arena, parts, limits.bytes, head, limits.lines, spill, 0) orelse
        return text;
    return std.mem.concat(arena, u8, &.{ result.head, result.note, result.tail });
}

/// The first words of the end marker of a script's cut text: json.decode and a script's line
/// loop look for them.
pub const SCRIPT_CUT = "[ymir: output cut here;";

/// The size of a whole text: its bytes and its lines (a last line with no '\n' counts).
pub const Size = struct {
    bytes: u64,
    lines: u64,

    pub fn of_text(text: []const u8) Size {
        return .{ .bytes = text.len, .lines = Parts.of_text(text).lines() };
    }

    pub fn over(size: Size) bool {
        return size.bytes > OUT_MAX or size.lines > OUT_LINES;
    }
};

/// A script's cut text: the kept head (it ends with a line end) and the end marker.
pub const ScriptCut = struct { kept: []const u8, mark: []const u8 };

/// A codemode script's tool text past the tool cap: its head (at a line end when one is near)
/// and a marker line that ends the text. A middle cut would hide lines while the text still
/// reads whole, so only the head is kept. `text`: the whole text, or its head when memory kept
/// no more; `size`: the whole text's size. `spill`: the file the caller wrote the whole text to
/// ("": none was saved). Null: the text fits.
pub fn script_cut(
    arena: std.mem.Allocator,
    text: []const u8,
    size: Size,
    spill: []const u8,
) error{OutOfMemory}!?ScriptCut {
    assert(text.len <= size.bytes);
    if (!size.over()) return null;
    var head: usize = @intCast(@min(OUT_MAX, line_end(text, OUT_LINES), text.len));
    if (head == OUT_MAX) {
        if (std.mem.findScalarLast(u8, text[0..head], '\n')) |newline| {
            if (newline >= head / 2) head = newline + 1;
        }
    }
    while (head > 0 and head < text.len and (text[head] & 0xC0) == 0x80) head -= 1;
    const ends_line = head > 0 and text[head - 1] == '\n';
    var mark: std.Io.Writer.Allocating = .init(arena);
    write_script_mark(&mark.writer, .{
        .kept = head,
        .total = size.bytes,
        .lines_kept = std.mem.count(u8, text[0..head], "\n") + @intFromBool(!ends_line),
        .lines = size.lines,
        .spill = spill,
    }) catch return error.OutOfMemory;
    const kept = if (head == 0 or ends_line)
        text[0..head]
    else
        try std.mem.concat(arena, u8, &.{ text[0..head], "\n" });
    return .{ .kept = kept, .mark = mark.written() };
}

const ScriptMark = struct {
    kept: u64,
    total: u64,
    lines_kept: u64,
    lines: u64,
    /// The file with the whole output; "": none was kept.
    spill: []const u8,
};

fn write_script_mark(writer: *std.Io.Writer, mark: ScriptMark) std.Io.Writer.Error!void {
    try writer.writeAll(SCRIPT_CUT ++ " this text is incomplete: ");
    try write_thousands(writer, mark.kept);
    try writer.writeAll(" of ");
    try write_thousands(writer, mark.total);
    try writer.print(" bytes, lines 1–{d} of {d}; ", .{ mark.lines_kept, mark.lines });
    if (mark.spill.len > 0) {
        try writer.print("whole output: {s}; read that file, not this text]\n", .{mark.spill});
    } else {
        try writer.writeAll("the whole output was not saved]\n");
    }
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
fn line_end(text: []const u8, count: u64) u64 {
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

test "harness cap: the large limit keeps a longer text whole and cuts it in the same shape" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fits = try arena.alloc(u8, 60 * 1024);
    @memset(fits, 'x');
    try testing.expect(Limits.standard.exceeded_by(fits));
    try testing.expect(!Limits.large.exceeded_by(fits));
    try testing.expectEqualStrings(fits, try cap_text_to(arena, fits, .large, ""));
    try testing.expect((try cap_text(arena, fits, "")).len < fits.len);

    const long = try arena.alloc(u8, 2 * LARGE_OUT_MAX);
    @memset(long, 'x');
    const out = try cap_text_to(arena, long, .large, "");
    try testing.expectEqual(Limits.large.head_bytes(), std.mem.find(u8, out, "\n[… ").?);
    try testing.expect(out.len > LARGE_OUT_MAX and out.len < LARGE_OUT_MAX + 256);

    var rows: std.ArrayList(u8) = .empty;
    for (0..LARGE_OUT_LINES) |_| try rows.appendSlice(arena, "r\n");
    try testing.expect(Limits.standard.exceeded_by(rows.items));
    try testing.expect(!Limits.large.exceeded_by(rows.items));
    try rows.appendSlice(arena, "r\nr\n");
    try testing.expect(Limits.large.exceeded_by(rows.items));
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

test "harness cap: a script's text past the cap keeps its head and gets the end marker" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var numbered: std.Io.Writer.Allocating = .init(arena);
    for (1..6001) |line| try numbered.writer.print("{d:0>9}\n", .{line});
    const lines = numbered.written();
    try testing.expectEqual(@as(?ScriptCut, null), try script_cut(
        arena,
        lines[0..100],
        .of_text(lines[0..100]),
        "/s/x.txt",
    ));
    // 6,000 lines of 10 bytes: the line cap keeps 2,000 lines, at a line end.
    const cut_lines = (try script_cut(arena, lines, .of_text(lines), "/s/x.txt")).?;
    try testing.expectEqualStrings(lines[0..20_000], cut_lines.kept);
    const expected_mark = SCRIPT_CUT ++ " this text is incomplete: 20,000 of 60,000 bytes, " ++
        "lines 1–2000 of 6000; whole output: /s/x.txt; read that file, not this text]\n";
    try testing.expectEqualStrings(expected_mark, cut_lines.mark);
    // No spill file: the marker says the whole text was not saved.
    const unsaved = (try script_cut(arena, lines, .of_text(lines), "")).?;
    try testing.expect(std.mem.endsWith(u8, unsaved.mark, "the whole output was not saved]\n"));
    // One line of 3- and 2-byte runes: the head stops before a rune and gets a line end.
    var runes: std.Io.Writer.Allocating = .init(arena);
    for (0..6000) |_| try runes.writer.writeAll("日本語é");
    const wide = (try script_cut(arena, runes.written(), .of_text(runes.written()), "")).?;
    try testing.expect(std.unicode.utf8ValidateSlice(wide.kept));
    try testing.expect(std.mem.endsWith(u8, wide.kept, "\n"));
    try testing.expect(wide.kept.len <= OUT_MAX + 1);
    try testing.expect(std.mem.find(u8, wide.mark, "bytes, lines 1–1 of 1;") != null);
    // A head that memory kept: the size of the whole text counts.
    const big: Size = .{ .bytes = 1_000_000, .lines = 100_000 };
    const kept_head = (try script_cut(arena, lines, big, "/s/y.txt")).?;
    try testing.expectEqualStrings(lines[0..20_000], kept_head.kept);
    try testing.expect(std.mem.find(u8, kept_head.mark, "20,000 of 1,000,000 bytes, lines " ++
        "1–2000 of 100000;") != null);
}

fn numbered_lines(arena: std.mem.Allocator, count: u32) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (1..count + 1) |line| out.writer.print("{d:0>9}\n", .{line}) catch return error.OutOfMemory;
    return out.written();
}

fn joined(arena: std.mem.Allocator, result: ?Cut) error{OutOfMemory}![]const u8 {
    const kept = result orelse return "";
    return std.mem.concat(arena, u8, &.{ kept.head, kept.note, kept.tail });
}

test "harness cap: the marker's words, a head-only cut, the line limit and the byte cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 3,000 lines of 10 bytes: 30,000 bytes, over the line cap only.
    const text = try numbered_lines(arena, 3000);
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{
            text[0..5000],
            "[… 10,000 bytes cut (lines 501–1500); whole output: /x/toolu_X.txt" ++
                " — read/grep it]\n",
            text[15000..],
        }),
        try cap_text(arena, text, "/x/toolu_X.txt"),
    );
    // grep, find and ls keep the head only.
    const head_only = try cut(arena, .of_text(text), CAP, CAP, OUT_LINES, "/x/toolu_Y.txt", 0);
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{
            text[0..20000],
            "[… 10,000 bytes cut (lines 2001–3000); whole output: /x/toolu_Y.txt" ++
                " — read/grep it]\n",
        }),
        try joined(arena, head_only),
    );
    const two_thousand = try numbered_lines(arena, 2000);
    try testing.expectEqualStrings(two_thousand, try cap_text(arena, two_thousand, "/s"));
    // Over the bytes, under the lines: the byte cut.
    const short = try numbered_lines(arena, 1900);
    const short_cut = try cut(arena, .of_text(short), 15_000, 3750, OUT_LINES, "", 0);
    const by_bytes = try joined(arena, short_cut);
    try testing.expect(std.mem.startsWith(u8, by_bytes, try numbered_lines(arena, 375)));
    try testing.expect(std.mem.find(u8, by_bytes, "bytes cut (lines 376–775)") != null);
    // CAP bytes exactly stay the same bytes.
    var exact: std.ArrayList(u8) = .empty;
    for (0..CAP / 2) |_| try exact.appendSlice(arena, "é");
    try testing.expectEqual(@as(usize, CAP), exact.items.len);
    try testing.expectEqualStrings(exact.items, try cap_text(arena, exact.items, "/x/y.txt"));
}

test "harness cap: a rune at the cut stays whole; one long line is one line; CRLF keeps its lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runes: std.ArrayList(u8) = .empty;
    for (0..5000) |_| try runes.appendSlice(arena, "日本語é");
    const wide = try cap_text(arena, runes.items, "/x/u.txt");
    try testing.expect(std.unicode.utf8ValidateSlice(wide));
    try testing.expect(std.mem.find(u8, wide, "(lines 1–1); whole output: /x/u.txt") != null);
    const long = try arena.alloc(u8, 100_000);
    @memset(long, 'x');
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{
            long[0..12_800],
            "\n[… 48,800 bytes cut (lines 1–1); whole output: /x/l.txt — read/grep it]\n",
            long[0..38_400],
        }),
        try cap_text(arena, long, "/x/l.txt"),
    );
    var crlf: std.ArrayList(u8) = .empty;
    for (1..3001) |line| try crlf.print(arena, "line {d:0>4}\r\n", .{line});
    const cut_crlf = try cap_text(arena, crlf.items, "/x/c.txt");
    const marker = std.mem.find(u8, cut_crlf, "[… ").?;
    try testing.expect(std.mem.endsWith(u8, cut_crlf[0..marker], "\r\n"));
    const end = "read/grep it]\n";
    const after = cut_crlf[std.mem.find(u8, cut_crlf, end).? + end.len ..];
    try testing.expect(std.mem.startsWith(u8, after, "line "));
    try testing.expect(std.mem.find(u8, cut_crlf, "(lines 501–1500)") != null);
}
