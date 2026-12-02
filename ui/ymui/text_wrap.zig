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
//! An emoji sequence is one grapheme whatever its measure (`EmojiJoin`): a sequence joined by
//! U+200D, an emoji with its skin tone, a flag (two regional indicators) and a keycap. A
//! renderer that draws such a grapheme as one glyph reads the same rule.
//!
//! A piece's width is the measure of its text, run by run, as the line draws: a kerning pair
//! across a space or a grapheme boundary counts, so a wrapped line fits its width as drawn.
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
    /// A replaced span, such as an image chip, is one unbreakable box.
    box_width: ?f32 = null,
    /// The width a line adds once for each piece of the run on it: the side padding of a chip
    /// that breaks across lines and draws one chip per line.
    pad: f32 = 0,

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

/// The nearest grapheme edge on a rendered run, measured from its left edge.
pub fn nearest_edge(measure: MeasureText, role: TextRole, text: []const u8, x: f32) u32 {
    assert(text.len <= std.math.maxInt(u32));
    const stop: u32 = @intCast(text.len);
    var at: u32 = 0;
    var left: f32 = 0;
    for (0..text.len) |_| {
        if (at == stop) break;
        const next = grapheme_end(measure, role, text, at, stop);
        const right = measure_width(measure, role, text[0..next]);
        if (x < (left + right) / 2) break;
        at = next;
        left = right;
    }
    return at;
}

fn measure_width(measure: MeasureText, role: TextRole, bytes: []const u8) f32 {
    if (bytes.len == 0) return 0;
    return measure.function(measure.renderer, role, bytes).width;
}

/// The codepoints that join an emoji grapheme after its first codepoint, whatever their
/// measure: U+200D and the pictograph after it, a skin tone after a pictograph, the second
/// regional indicator of a flag, U+20E3 after a keycap base (a digit, # or *), a tag after a
/// pictograph, and a variation selector after any codepoint. Feed the codepoints in order;
/// the first that does not join starts the next grapheme.
pub const EmojiJoin = struct {
    first: u21,
    last: u21,
    /// The codepoints taken, the first one included.
    count: u32 = 1,
    /// A codepoint that shows joined: a joined pictograph, a skin tone, the second indicator
    /// of a flag, or the keycap mark. The grapheme draws as one wide emoji.
    sequence: bool = false,
    /// U+FE0F joined: the emoji presentation, two cells wide.
    presentation: bool = false,

    pub fn init(first: u21) EmojiJoin {
        return .{ .first = first, .last = first };
    }

    /// Takes `codepoint` when it joins the grapheme; false: it starts the next one.
    pub fn take(join: *EmojiJoin, codepoint: u21) bool {
        if (join.count >= GRAPHEME_CODEPOINTS_MAX) return false;
        const joins = switch (codepoint) {
            0xfe0e => true,
            0xfe0f => presentation: {
                join.presentation = true;
                break :presentation true;
            },
            ZERO_WIDTH_JOINER => is_pictographic(join.first) and join.last != ZERO_WIDTH_JOINER,
            0x1f3fb...0x1f3ff => skin: {
                const after = is_pictographic(join.last);
                join.sequence = join.sequence or after;
                break :skin after;
            },
            0x1f1e6...0x1f1ff => flag: {
                const second = join.count == 1 and is_regional_indicator(join.first);
                join.sequence = join.sequence or second;
                break :flag second;
            },
            0x20e3 => keycap: {
                const after = is_keycap_base(join.first) and
                    (join.last == join.first or join.last == 0xfe0f);
                join.sequence = join.sequence or after;
                break :keycap after;
            },
            0xe0020...0xe007f => is_pictographic(join.first),
            else => joined: {
                const after = join.last == ZERO_WIDTH_JOINER and is_pictographic(codepoint);
                join.sequence = join.sequence or after;
                break :joined after;
            },
        };
        if (!joins) return false;
        join.last = codepoint;
        join.count += 1;
        assert(join.count <= GRAPHEME_CODEPOINTS_MAX);
        return true;
    }
};

const ZERO_WIDTH_JOINER: u21 = 0x200d;

fn is_regional_indicator(codepoint: u21) bool {
    return codepoint >= 0x1f1e6 and codepoint <= 0x1f1ff;
}

fn is_keycap_base(codepoint: u21) bool {
    return switch (codepoint) {
        '0'...'9', '#', '*' => true,
        else => false,
    };
}

/// The pictographs that start or continue an emoji sequence: the emoji blocks and the older
/// symbols that have an emoji form. A close cover of the Unicode Extended_Pictographic
/// property; the regional indicators and the skin tones are not in it.
pub fn is_pictographic(codepoint: u21) bool {
    return switch (codepoint) {
        0xa9, 0xae, 0x203c, 0x2049, 0x2122, 0x2139 => true,
        0x2194...0x21aa, 0x231a...0x23ff, 0x24c2, 0x25aa...0x25fe => true,
        0x2600...0x27bf, 0x2934...0x2935, 0x2b05...0x2b55 => true,
        0x3030, 0x303d, 0x3297, 0x3299 => true,
        0x1f000...0x1f1e5, 0x1f200...0x1f3fa, 0x1f400...0x1faff, 0x1fc00...0x1fffd => true,
        else => false,
    };
}

/// The codepoint at `position`; a bad or cut sequence is U+FFFD.
fn codepoint_at(text: []const u8, position: u32, stop: u32) u21 {
    const end = codepoint_end(text, position, stop);
    return std.unicode.utf8Decode(text[position..end]) catch std.unicode.replacement_character;
}

/// The end of the grapheme at `position`: the next codepoints that join an emoji grapheme
/// (`EmojiJoin`) or add no width.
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
    var join: EmojiJoin = .init(codepoint_at(text, position, stop));
    var unit_width = measure_width(measure, role, text[position..end]);
    for (1..GRAPHEME_CODEPOINTS_MAX) |_| {
        if (end == stop) break;
        const next = codepoint_end(text, end, stop);
        const joins = join.take(codepoint_at(text, end, stop));
        const joined = measure_width(measure, role, text[position..next]);
        if (!joins and joined > unit_width) break;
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
    /// The open piece: its start and the end of its last word.
    piece_start: u32 = 0,
    piece_end: u32 = 0,
    /// The start of the open piece's last word or grapheme (else of the piece), and the
    /// piece's width up to `piece_end`.
    anchor: u32 = 0,
    x: f32 = 0,
    /// The open piece has a word or the indent.
    filled: bool = false,
    /// A word came: later spaces are not the indent.
    started: bool = false,

    fn width_of(wrapper: *const Wrapper, role: TextRole, bytes: []const u8) f32 {
        return measure_width(wrapper.measure, role, bytes);
    }

    /// The width of the bytes from `start` to `end` as they draw: the measure of each run's
    /// part, so the kerning across a space or a grapheme boundary counts.
    fn span_width(wrapper: *const Wrapper, start: u32, end: u32) f32 {
        const first = std.sort.partitionPoint(Run, wrapper.runs, start, run_ends_before);
        var total: f32 = 0;
        for (wrapper.runs[first..]) |run| {
            if (run.start >= end) break;
            const from = @max(run.start, start);
            const to = @min(run.end(), end);
            total += run.box_width orelse
                wrapper.width_of(run.role, wrapper.text[from..to]) + run.pad;
        }
        return total;
    }

    fn run_ends_before(start: u32, run: Run) bool {
        return run.end() <= start;
    }

    /// Puts the word or grapheme from `start` to `end` on the open piece, or on a new piece
    /// when it does not fit. The piece's new width is its width less the measure from
    /// `anchor` to its end, plus the measure from `anchor` to `end`: the kerning across the
    /// spaces counts, and each word is measured a bounded number of times, so the cost stays
    /// linear in the line.
    fn place(wrapper: *Wrapper, start: u32, end: u32) Allocator.Error!void {
        assert(wrapper.anchor <= wrapper.piece_end and wrapper.piece_end <= start);
        const width = wrapper.x + wrapper.span_width(wrapper.anchor, end) -
            wrapper.span_width(wrapper.anchor, wrapper.piece_end);
        if (wrapper.filled and width > wrapper.width) {
            try wrapper.emit(start);
            wrapper.x = wrapper.span_width(start, end);
        } else {
            wrapper.x = width;
        }
        wrapper.anchor = start;
        wrapper.piece_end = end;
        wrapper.filled = true;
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
            if (run.box_width != null) {
                if (token_start) |start| {
                    try wrapper.finish(start, token_end, token_space, token_width);
                    token_start = null;
                }
                wrapper.started = true;
                try wrapper.place(run.start, run.end());
                token_end = run.end();
                continue;
            }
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
            // The spaces after a word show only before the next word, in its piece's width.
            // The indent stays on the first line.
            if (!wrapper.started) {
                wrapper.x = wrapper.span_width(wrapper.piece_start, end);
                wrapper.piece_end = end;
                wrapper.filled = true;
            }
            return;
        }
        wrapper.started = true;
        if (token_width > wrapper.width) return wrapper.split(start, end);
        try wrapper.place(start, end);
    }

    /// Ends the open piece; the next one starts at `start`.
    fn emit(wrapper: *Wrapper, start: u32) Allocator.Error!void {
        const piece: Piece = .{ .start = wrapper.piece_start, .end = wrapper.piece_end };
        try wrapper.out.append(wrapper.gpa, piece);
        wrapper.piece_start = start;
        wrapper.piece_end = start;
        wrapper.anchor = start;
        wrapper.x = 0;
        wrapper.filled = false;
    }

    /// A word wider than the width fills the open piece and the next ones grapheme by
    /// grapheme; a piece takes at least one grapheme. `place` measures a grapheme with the
    /// one before it: the pair's kerning counts, and the cost stays linear in the word.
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
                try wrapper.place(position, unit_end);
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

test "ymui text_wrap: an inline box uses its drawn width and never splits" {
    const gpa = std.testing.allocator;
    var measure_state: TestMeasure = .{};
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    const text = "a [Image #1] b";
    const runs = [_]Run{
        .{ .start = 0, .len = 2 },
        .{ .start = 2, .len = 10, .box_width = 13 },
        .{ .start = 12, .len = 2 },
    };
    try wrap(gpa, .of(&measure_state), text, &runs, 14, &pieces);
    try std.testing.expectEqualSlices(Piece, &.{
        .{ .start = 0, .end = 1 }, .{ .start = 2, .end = 12 }, .{ .start = 13, .end = 14 },
    }, pieces.items);
    pieces.clearRetainingCapacity();
    try wrap(gpa, .of(&measure_state), text, &runs, 5, &pieces);
    try std.testing.expectEqual(Piece{ .start = 2, .end = 12 }, pieces.items[1]);
    try std.testing.expectEqual(3, pieces.items.len);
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

/// A cell measure that kerns: a letter next to a space, and the pair "ab", are a quarter and a
/// half cell narrower than their cells.
const KernMeasure = struct {
    calls: u32 = 0,

    pub fn measure_text(_: *KernMeasure, _: TextRole, bytes: []const u8) Size {
        var width: f32 = @floatFromInt(bytes.len);
        for (bytes[0..bytes.len -| 1], bytes[@min(1, bytes.len)..]) |left, right| {
            if (is_space(left) != is_space(right)) width -= 0.25;
            if (left == 'a' and right == 'b') width -= 0.5;
        }
        return .{ .width = width, .height = 1 };
    }
};

/// Each piece of `text` wrapped at `width` measures, as one run, at most `width`; with the
/// next word it measures more. Returns the pieces joined by `|`.
fn expect_kern_wrap(expected: []const u8, text: []const u8, width: f32) !void {
    const gpa = std.testing.allocator;
    var measure_state: KernMeasure = .{};
    const measure: MeasureText = .of(&measure_state);
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    try wrap_plain(gpa, measure, text, width, &pieces);
    var joined: std.Io.Writer.Allocating = .init(gpa);
    defer joined.deinit();
    for (pieces.items, 0..) |piece, index| {
        if (index > 0) try joined.writer.writeByte('|');
        try joined.writer.writeAll(text[piece.start..piece.end]);
        try std.testing.expect(measure_width(measure, .ui, text[piece.start..piece.end]) <= width);
    }
    try std.testing.expectEqualStrings(expected, joined.written());
}

test "ymui text_wrap: a line's width is its joined measure, with the kerning at the spaces" {
    // "ab ab ab" measures 8 - 4 × 0.25 - 3 × 0.5 = 5.5; the sum of its words and spaces is
    // 6.5. At 6 it fits as drawn.
    try expect_kern_wrap("ab ab ab", "ab ab ab", 6);
    try expect_kern_wrap("ab ab|ab", "ab ab ab", 5.25);
    // "ab ab" measures 3.5: at 3.4 each word goes on its own line.
    try expect_kern_wrap("ab|ab|ab", "ab ab ab", 3.4);
}

test "ymui text_wrap: a split word counts the kerning of each pair it keeps" {
    // "abab" measures 3: the sum of its graphemes, 4, would break it after "aba".
    try expect_kern_wrap("abab|abab", "abababab", 3);
    try expect_kern_wrap("ab|ab|ab|ab", "abababab", 2);
}

test "ymui text_wrap: an emoji sequence is one grapheme whatever its measure" {
    // The keycap mark adds a cell in this measure; the keycap stays one grapheme.
    try expect_wrap("x|1\u{fe0f}\u{20e3}|y", "x1\u{fe0f}\u{20e3}y", 1);
    try expect_cut("y", "x1\u{fe0f}\u{20e3}y", 2);
    var join: EmojiJoin = .init(0x1f1ef);
    try std.testing.expect(join.take(0x1f1f5));
    try std.testing.expect(join.sequence);
    // A third indicator starts the next flag.
    try std.testing.expect(!join.take(0x1f1fa));
    // U+200D joins a pictograph, not a letter.
    var family: EmojiJoin = .init(0x1f468);
    try std.testing.expect(family.take(0x200d));
    try std.testing.expect(!family.sequence);
    try std.testing.expect(family.take(0x1f469));
    try std.testing.expect(family.sequence);
    var letter: EmojiJoin = .init('a');
    try std.testing.expect(!letter.take(0x200d));
    try std.testing.expect(!letter.take(0x1f3fd));
    // A skin tone after a pictograph; a presentation selector after anything.
    var thumb: EmojiJoin = .init(0x1f44d);
    try std.testing.expect(thumb.take(0x1f3fd));
    var heart: EmojiJoin = .init(0x2764);
    try std.testing.expect(heart.take(0xfe0f));
    try std.testing.expect(heart.presentation and !heart.sequence);
    // A long sequence stops at GRAPHEME_CODEPOINTS_MAX codepoints.
    var long: EmojiJoin = .init(0x1f468);
    var taken: u32 = 1;
    for (0..2 * GRAPHEME_CODEPOINTS_MAX) |_| {
        if (!long.take(0xfe0f)) break;
        taken += 1;
    }
    try std.testing.expectEqual(GRAPHEME_CODEPOINTS_MAX, taken);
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
