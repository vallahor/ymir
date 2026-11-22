//! Soft wrap of one line of text to a width with the renderer's text measure. A line breaks
//! at spaces; a word wider than the width breaks between two graphemes. The measure decides
//! what a grapheme is: a codepoint that adds no width to the codepoints before it (a combining
//! mark, a variation selector, a joined emoji) stays with them, so a renderer that measures
//! graphemes in cells gives a cell-correct break. The spaces at a break do not show; the
//! spaces at the start of the line show, as its indent.
//!
//! The text that shows is a list of runs, each in its text role. Bytes between two runs (the
//! marks of markdown) do not show and do not break a word.
//!
//! `cut_start` gives the first byte of a line moved sideways: the same grapheme rule, so a
//! view never starts on a combining mark, a joined emoji's tail or the half of a wide
//! character.

const std = @import("std");
const metrics = @import("metrics.zig");
const context = @import("context.zig");

const Allocator = std.mem.Allocator;
const TextRole = metrics.TextRole;
const Size = metrics.Size;
const MeasureText = context.MeasureText;
const assert = std.debug.assert;

/// The codepoints of one grapheme in a long word; the next codepoint starts a new grapheme.
pub const GRAPHEME_CODEPOINTS_MAX: u32 = 16;

/// A part of the line that shows: the bytes `[start, start + len)` in `role`.
pub const Run = struct {
    start: u32,
    len: u32,
    role: TextRole = .ui,

    fn end(run: Run) u32 {
        return run.start + run.len;
    }
};

/// One wrapped line: the bytes `[start, end)` of the text. Bytes in it that are in no run do
/// not show.
pub const Piece = struct {
    start: u32,
    end: u32,
};

/// Appends the wrapped lines of `text` at `width` to `out`: at least one. `runs` are in order
/// and do not overlap; with no runs the line is one empty piece.
pub fn wrap(
    gpa: Allocator,
    measure: MeasureText,
    text: []const u8,
    runs: []const Run,
    width: f32,
    out: *std.ArrayList(Piece),
) Allocator.Error!void {
    assert(text.len <= std.math.maxInt(u32));
    const before = out.items.len;
    var wrapper: Wrapper = .{
        .gpa = gpa,
        .measure = measure,
        .text = text,
        .runs = runs,
        .width = width,
        .out = out,
    };
    if (runs.len > 0) {
        wrapper.piece_start = runs[0].start;
        wrapper.piece_end = runs[0].start;
    }
    try wrapper.tokens();
    try out.append(gpa, .{ .start = wrapper.piece_start, .end = wrapper.piece_end });
    assert(out.items.len > before);
}

/// The plain text as one run in role `.ui`.
pub fn wrap_plain(
    gpa: Allocator,
    measure: MeasureText,
    text: []const u8,
    width: f32,
    out: *std.ArrayList(Piece),
) Allocator.Error!void {
    const runs = [_]Run{.{ .start = 0, .len = @intCast(text.len) }};
    try wrap(gpa, measure, text, if (text.len == 0) &.{} else &runs, width, out);
}

/// The first byte of `text` in a view that starts `offset` to the right of its start: the
/// start of the first grapheme that starts at `offset` or after it. A grapheme across the
/// offset does not show. An offset past the text gives its length.
pub fn cut_start(measure: MeasureText, role: TextRole, text: []const u8, offset: f32) u32 {
    assert(text.len <= std.math.maxInt(u32));
    if (offset <= 0) return 0;
    const stop: u32 = @intCast(text.len);
    var position: u32 = 0;
    var x: f32 = 0;
    // Each round moves on at least one byte.
    for (0..text.len) |_| {
        if (position == stop or x >= offset) break;
        const unit_end = grapheme_end(measure, role, text, position, stop);
        x += measure_width(measure, role, text[position..unit_end]);
        position = unit_end;
    }
    assert(position <= stop);
    return position;
}

fn measure_width(measure: MeasureText, role: TextRole, bytes: []const u8) f32 {
    if (bytes.len == 0) return 0;
    return measure.function(measure.renderer, role, bytes).width;
}

/// The end of the grapheme at `position`: the next codepoints that add no width.
fn grapheme_end(
    measure: MeasureText,
    role: TextRole,
    text: []const u8,
    position: u32,
    stop: u32,
) u32 {
    assert(position < stop);
    var end = codepoint_end(text, position, stop);
    // An ASCII byte before an ASCII byte (or the end): nothing joins it.
    if (text[position] < 0x80 and (end == stop or text[end] < 0x80)) return end;
    var unit_width = measure_width(measure, role, text[position..end]);
    for (1..GRAPHEME_CODEPOINTS_MAX) |_| {
        if (end == stop) break;
        const next = codepoint_end(text, end, stop);
        const joined = measure_width(measure, role, text[position..next]);
        if (joined > unit_width) break;
        unit_width = joined;
        end = next;
    }
    return end;
}

const Wrapper = struct {
    gpa: Allocator,
    measure: MeasureText,
    text: []const u8,
    runs: []const Run,
    width: f32,
    out: *std.ArrayList(Piece),
    /// The open piece: its start, the end of its last word and its width.
    piece_start: u32 = 0,
    piece_end: u32 = 0,
    x: f32 = 0,
    /// The open piece has a word or the indent.
    filled: bool = false,
    /// The width of the spaces after the last word: they show only before the next word.
    pending: f32 = 0,
    /// A word came: later spaces are not the indent.
    started: bool = false,

    fn width_of(wrapper: *const Wrapper, role: TextRole, bytes: []const u8) f32 {
        return measure_width(wrapper.measure, role, bytes);
    }

    /// Reads the runs as words and spaces; a word or a space goes on across two runs.
    fn tokens(wrapper: *Wrapper) Allocator.Error!void {
        const text = wrapper.text;
        var token_start: ?u32 = null;
        var token_end: u32 = 0;
        var token_space = false;
        var token_width: f32 = 0;
        for (wrapper.runs) |run| {
            assert(run.end() <= text.len);
            assert(run.start >= token_end);
            var position = run.start;
            // Each round moves on at least one byte.
            while (position < run.end()) {
                const space = is_space(text[position]);
                const end = segment_end(text, position, run.end(), space);
                const segment_width = wrapper.width_of(run.role, text[position..end]);
                if (token_start != null and token_space == space) {
                    token_width += segment_width;
                } else {
                    if (token_start) |start| {
                        try wrapper.finish(start, token_end, token_space, token_width);
                    }
                    token_start = position;
                    token_space = space;
                    token_width = segment_width;
                }
                token_end = end;
                position = end;
            }
        }
        if (token_start) |start| try wrapper.finish(start, token_end, token_space, token_width);
    }

    fn finish(
        wrapper: *Wrapper,
        start: u32,
        end: u32,
        space: bool,
        token_width: f32,
    ) Allocator.Error!void {
        assert(start < end);
        if (space) {
            if (wrapper.started) {
                wrapper.pending += token_width;
            } else {
                // The indent stays on the first line.
                wrapper.x += token_width;
                wrapper.piece_end = end;
                wrapper.filled = true;
            }
            return;
        }
        wrapper.started = true;
        if (token_width > wrapper.width) return wrapper.split(start, end);
        if (wrapper.filled and wrapper.x + wrapper.pending + token_width > wrapper.width) {
            try wrapper.emit(start);
        }
        wrapper.x += wrapper.pending + token_width;
        wrapper.pending = 0;
        wrapper.piece_end = end;
        wrapper.filled = true;
    }

    /// Ends the open piece; the next one starts at `start`.
    fn emit(wrapper: *Wrapper, start: u32) Allocator.Error!void {
        const piece: Piece = .{ .start = wrapper.piece_start, .end = wrapper.piece_end };
        try wrapper.out.append(wrapper.gpa, piece);
        wrapper.piece_start = start;
        wrapper.piece_end = start;
        wrapper.x = 0;
        wrapper.pending = 0;
        wrapper.filled = false;
    }

    /// A word wider than the width fills the open piece and the next ones grapheme by
    /// grapheme; a piece takes at least one grapheme.
    fn split(wrapper: *Wrapper, start: u32, end: u32) Allocator.Error!void {
        for (wrapper.runs) |run| {
            if (run.end() <= start) continue;
            if (run.start >= end) break;
            var position = @max(start, run.start);
            const stop = @min(end, run.end());
            // Each round moves on at least one byte.
            while (position < stop) {
                const unit_end =
                    grapheme_end(wrapper.measure, run.role, wrapper.text, position, stop);
                const unit_width = wrapper.width_of(run.role, wrapper.text[position..unit_end]);
                if (wrapper.filled and wrapper.x + wrapper.pending + unit_width > wrapper.width) {
                    try wrapper.emit(position);
                }
                wrapper.x += wrapper.pending + unit_width;
                wrapper.pending = 0;
                wrapper.piece_end = unit_end;
                wrapper.filled = true;
                position = unit_end;
            }
        }
    }
};

fn is_space(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// The end of the spaces (`space`) or of the other bytes from `position`, at most `stop`.
fn segment_end(text: []const u8, position: u32, stop: u32, space: bool) u32 {
    var end = position;
    while (end < stop and is_space(text[end]) == space) end += 1;
    return end;
}

/// The end of the UTF-8 sequence at `position`; a bad or cut sequence is one byte.
fn codepoint_end(text: []const u8, position: u32, stop: u32) u32 {
    assert(position < stop);
    const length = std.unicode.utf8ByteSequenceLength(text[position]) catch 1;
    if (position + length > stop) return position + 1;
    return position + length;
}

/// A cell measure for the tests: a CJK ideograph or an emoji takes two cells, a combining
/// mark, a variation selector or a zero width joiner none, another codepoint one.
const TestMeasure = struct {
    /// A field: a pointer to a type with no size is no renderer pointer.
    calls: u32 = 0,

    pub fn measure_text(_: *TestMeasure, _: TextRole, bytes: []const u8) Size {
        var cells: f32 = 0;
        var view = std.unicode.Utf8View.initUnchecked(bytes);
        var codepoints = view.iterator();
        var previous_joiner = false;
        while (codepoints.nextCodepoint()) |codepoint| {
            const zero = (codepoint >= 0x300 and codepoint <= 0x36f) or codepoint == 0x200d or
                (codepoint >= 0xfe00 and codepoint <= 0xfe0f) or
                (codepoint >= 0x1f3fb and codepoint <= 0x1f3ff);
            const wide = (codepoint >= 0x4e00 and codepoint <= 0x9fff) or codepoint >= 0x1f300;
            if (!zero and !previous_joiner) cells += if (wide) 2 else 1;
            previous_joiner = codepoint == 0x200d;
        }
        return .{ .width = cells, .height = 1 };
    }
};

/// The wrapped lines of `text` at `width`, joined by `|`.
fn expect_wrap(expected: []const u8, text: []const u8, width: f32) !void {
    const gpa = std.testing.allocator;
    var measure_state: TestMeasure = .{};
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    try wrap_plain(gpa, .of(&measure_state), text, width, &pieces);
    var joined: std.Io.Writer.Allocating = .init(gpa);
    defer joined.deinit();
    for (pieces.items, 0..) |piece, index| {
        if (index > 0) try joined.writer.writeByte('|');
        try joined.writer.writeAll(text[piece.start..piece.end]);
    }
    try std.testing.expectEqualStrings(expected, joined.written());
}

test "ymui text_wrap: words break at spaces, the spaces at a break do not show" {
    try expect_wrap("the quick|brown fox", "the quick brown fox", 10);
    try expect_wrap("the quick brown fox", "the quick brown fox", 19);
    try expect_wrap("ab|cd", "ab    cd", 4);
    try expect_wrap("ab", "ab   ", 2);
}

test "ymui text_wrap: an empty line is one empty piece; the indent shows" {
    try expect_wrap("", "", 10);
    try expect_wrap("  ab|cd", "  ab cd", 4);
}

test "ymui text_wrap: a word wider than the width breaks at a cell" {
    try expect_wrap("abcd|efgh|ij", "abcdefghij", 4);
    try expect_wrap("ab c|defg|hi", "ab cdefghi", 4);
    // A width under one grapheme: each piece takes one grapheme.
    try expect_wrap("a|b", "ab", 0);
}

test "ymui text_wrap: wide characters take two cells and do not split" {
    try expect_wrap("中文|字符", "中文字符", 4);
    try expect_wrap("中|文", "中文", 3);
    try expect_wrap("a|中|b", "a中b", 2);
}

test "ymui text_wrap: a combining mark and a joined emoji stay with their grapheme" {
    // e and U+0301 make one cell.
    try expect_wrap("e\u{301}e\u{301}|e\u{301}", "e\u{301}e\u{301}e\u{301}", 2);
    // A thumb with a skin tone, then a family joined by U+200D: two cells each.
    const emoji = "\u{1f44d}\u{1f3fd}\u{1f468}\u{200d}\u{1f469}";
    try expect_wrap("\u{1f44d}\u{1f3fd}|\u{1f468}\u{200d}\u{1f469}", emoji, 3);
}

/// The text of `text` in a view that starts `offset` cells to the right.
fn expect_cut(expected: []const u8, text: []const u8, offset: f32) !void {
    var measure_state: TestMeasure = .{};
    const start = cut_start(.of(&measure_state), .mono, text, offset);
    try std.testing.expectEqualStrings(expected, text[start..]);
}

test "ymui text_wrap: a cut starts at a cell; an offset past the text shows nothing" {
    try expect_cut("abcd", "abcd", 0);
    try expect_cut("cd", "abcd", 2);
    try expect_cut("", "abcd", 4);
    try expect_cut("", "abcd", 9);
}

test "ymui text_wrap: a cut never starts on a combining mark" {
    // e and U+0301 make one cell: an offset of one cell starts at the second e, not at its
    // mark.
    try expect_cut("e\u{301}x", "e\u{301}e\u{301}x", 1);
    try expect_cut("x", "e\u{301}e\u{301}x", 2);
}

test "ymui text_wrap: a cut never starts in a joined emoji" {
    // A family joined by U+200D is one grapheme of two cells: a cut inside it starts after it.
    const family = "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}";
    try expect_cut("ab", "a" ++ family ++ "ab", 2);
    try expect_cut("ab", "a" ++ family ++ "ab", 3);
    try expect_cut(family ++ "ab", "a" ++ family ++ "ab", 1);
}

test "ymui text_wrap: a cut never starts on the second half of a wide character" {
    // 中 takes cells 1 and 2: a cut at cell 2 starts at 文, not at the half of 中.
    try expect_cut("文b", "a中文b", 2);
    try expect_cut("中文b", "a中文b", 1);
    try expect_cut("文b", "a中文b", 3);
}

test "ymui text_wrap: a word goes on across two runs; bytes between runs do not show" {
    const gpa = std.testing.allocator;
    var measure_state: TestMeasure = .{};
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    // `ab**cd** ef`: the marks are in no run, so `abcd` is one word of four cells.
    const text = "ab**cd** ef";
    const runs = [_]Run{
        .{ .start = 0, .len = 2 },
        .{ .start = 4, .len = 2, .role = .bold },
        .{ .start = 8, .len = 3 },
    };
    try wrap(gpa, .of(&measure_state), text, &runs, 5, &pieces);
    try std.testing.expectEqual(2, pieces.items.len);
    try std.testing.expectEqual(Piece{ .start = 0, .end = 6 }, pieces.items[0]);
    try std.testing.expectEqual(Piece{ .start = 9, .end = 11 }, pieces.items[1]);
}
