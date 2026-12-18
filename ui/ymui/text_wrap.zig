//! Soft wrap of one line of text to a width with the renderer's text measure. A line breaks
//! at spaces and at the break opportunities of the Unicode line breaking rules (`uax14`):
//! between two CJK ideographs, after a hyphen or a dash, never before closing punctuation,
//! after opening punctuation, inside glue or a combining or emoji sequence. A unit between two
//! opportunities that is wider than the width breaks between two graphemes. The measure decides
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
/// Bidirectional levels and visual runs (UAX #9).
pub const bidi = @import("bidi.zig");
/// Line break opportunities (UAX #14).
pub const uax14 = @import("uax14.zig");
const context = @import("context.zig");

const Allocator = std.mem.Allocator;
const TextRole = metrics.TextRole;
const Size = metrics.Size;
const MeasureText = context.MeasureText;
const assert = std.debug.assert;

/// The codepoints of one grapheme in a long word; the next codepoint starts a new grapheme.
pub const GRAPHEME_CODEPOINTS_MAX: u32 = 16;

/// Paragraphs up to this byte length use cached whole-paragraph shaping via `MeasureText.fit_from`
/// so width changes re-break lines in O(n) arithmetic without re-shaping. Longer paragraphs fall
/// back to the incremental word wrapper.
pub const PARA_SHAPE_MAX: usize = 16 * 1024;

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
    if (measure.fit_from_function != null and runs.len == 1) {
        const run = runs[0];
        assert(run.end() <= text.len);
        if (run.box_width == null and run.pad == 0 and run.len > 0 and run.len <= PARA_SHAPE_MAX) {
            try wrap_fit_from(gpa, measure, text, run, width, out);
            assert(out.items.len > before);
            return;
        }
    }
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
    /// The line break context of the shown codepoints read so far.
    line_break: uax14.State = .{},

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
                (wrapper.width_of(run.role, wrapper.text[from..to]) + run.pad);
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
                // A box is one object: the text after it starts a new break context.
                wrapper.line_break = .{};
                continue;
            }
            var position = run.start;
            // Each round moves on at least one byte.
            while (position < run.end()) {
                const space = is_space(text[position]);
                const segment = if (space)
                    wrapper.space_segment(position, run.end())
                else
                    wrapper.word_segment(position, run.end());
                const end = segment.end;
                const segment_width = wrapper.width_of(run.role, text[position..end]);
                if (token_start != null and token_space == space and !segment.break_before) {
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

    const Segment = struct {
        end: u32,
        /// A line may break before the segment's first byte inside a word.
        break_before: bool,
    };

    /// The spaces from `position`, at most `stop`, read into the break context.
    fn space_segment(wrapper: *Wrapper, position: u32, stop: u32) Segment {
        const end = segment_end(wrapper.text, position, stop, true);
        for (wrapper.text[position..end]) |byte| {
            wrapper.line_break = wrapper.line_break.step(byte).state;
        }
        return .{ .end = end, .break_before = false };
    }

    /// The bytes from `position` up to a space, `stop` or the next break opportunity, read
    /// into the break context. Each round reads one codepoint; a codepoint before a break is
    /// left unread, for the next segment.
    fn word_segment(wrapper: *Wrapper, position: u32, stop: u32) Segment {
        const text = wrapper.text;
        var at = position;
        var break_before = false;
        while (at < stop and !is_space(text[at])) {
            const next = codepoint_end(text, at, stop);
            const result = wrapper.line_break.step(uax14.decode(text[at..next]));
            if (result.action.is_break()) {
                if (at > position) break;
                break_before = true;
            }
            wrapper.line_break = result.state;
            at = next;
        }
        assert(at > position);
        return .{ .end = at, .break_before = break_before };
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

/// Wraps a single plain run using cached whole-paragraph shaping (`MeasureText.fit_from`).
/// Every call passes the full run slice so repeated wraps at different widths hit the paragraph
/// shaping cache without re-shaping.
fn wrap_fit_from(
    gpa: Allocator,
    measure: MeasureText,
    text: []const u8,
    run: Run,
    width: f32,
    out: *std.ArrayList(Piece),
) Allocator.Error!void {
    const base = run.start;
    const para = text[base..run.end()];
    const para_len: u32 = @intCast(para.len);
    const label: metrics.LabelType = .{ .role = run.role };

    var first_word: u32 = 0;
    while (first_word < para_len and is_space(para[first_word])) first_word += 1;
    if (first_word == para_len) {
        try out.append(gpa, .{ .start = base, .end = base + para_len });
        return;
    }

    var trimmed_end: u32 = para_len;
    while (trimmed_end > first_word and is_space(para[trimmed_end - 1])) trimmed_end -= 1;

    var breaks: BreakScanner = .init(para);
    var pos: u32 = 0;
    // Each iteration advances `pos` by at least one byte.
    for (0..para_len) |_| {
        if (pos >= trimmed_end) break;
        const fit = measure.fit_from(label, para, pos, width).?;
        const fit_len: u32 = @intCast(@min(fit.len, para_len - pos));
        if (pos + fit_len >= trimmed_end) {
            try out.append(gpa, .{ .start = base + pos, .end = base + trimmed_end });
            return;
        }

        const cut = pos + fit_len;
        if (is_space(para[cut])) {
            var hang = cut;
            while (hang < trimmed_end and is_space(para[hang])) hang += 1;
            var end = cut;
            while (end > pos and is_space(para[end - 1])) end -= 1;
            if (end > pos) {
                try out.append(gpa, .{ .start = base + pos, .end = base + end });
            } else {
                // Leading indent overflowed before the first word: keep the indent on its line.
                try out.append(gpa, .{ .start = base + pos, .end = base + hang });
            }
            pos = hang;
            continue;
        }

        // `cut` is at or inside a non-space unit `[word_start, word_end)` between two break
        // opportunities; no space lies between the opportunity before `cut` and `cut`.
        const previous = breaks.last_at_or_before(cut);
        const word_start = if (previous > pos) previous else pos;
        var word_end = cut;
        while (word_end < breaks.next and word_end < trimmed_end and !is_space(para[word_end])) {
            word_end += 1;
        }

        if (word_start > pos) {
            // Check whether the word fits on a line of its own; if so, break before it.
            const word_fit = measure.fit_from(label, para, word_start, width).?;
            if (word_fit.len >= word_end - word_start) {
                var end = word_start;
                while (end > pos and is_space(para[end - 1])) end -= 1;
                if (end > pos) {
                    try out.append(gpa, .{ .start = base + pos, .end = base + end });
                } else {
                    try out.append(gpa, .{ .start = base + pos, .end = base + word_start });
                }
                pos = word_start;
                continue;
            }
            // The word is wider than `width`: fit as many whole graphemes as fit on the current
            // line, matching `Wrapper.split`.
            const g = last_grapheme_before(measure, label, para, word_start, cut, word_end);
            if (g > word_start) {
                try out.append(gpa, .{ .start = base + pos, .end = base + g });
                pos = g;
                while (pos < trimmed_end and is_space(para[pos])) pos += 1;
            } else {
                var end = word_start;
                while (end > pos and is_space(para[end - 1])) end -= 1;
                if (end > pos) {
                    try out.append(gpa, .{ .start = base + pos, .end = base + end });
                } else {
                    try out.append(gpa, .{ .start = base + pos, .end = base + word_start });
                }
                pos = word_start;
            }
            continue;
        }

        // The piece starts at a word wider than `width`: take the last grapheme at or before
        // `cut`, or at least one grapheme so progress is guaranteed.
        var g = last_grapheme_before(measure, label, para, pos, cut, word_end);
        if (g == pos) {
            g = next_grapheme_fit(measure, label, para, pos, word_end);
        }
        assert(g > pos);
        try out.append(gpa, .{ .start = base + pos, .end = base + g });
        pos = g;
        while (pos < trimmed_end and is_space(para[pos])) pos += 1;
    }
}

/// The break opportunities of one paragraph, read forward once: a position after spaces, or a
/// break (`uax14`) between two codepoints that are not spaces; the rule `Wrapper` reads. The
/// line starts move forward, so the scan is linear in the paragraph.
const BreakScanner = struct {
    para: []const u8,
    state: uax14.State = .{},
    /// The next byte to read.
    at: u32 = 0,
    /// The last opportunity passed (0 for none) and the next one, or the paragraph's end.
    previous: u32 = 0,
    next: u32 = 0,

    fn init(para: []const u8) BreakScanner {
        var scanner: BreakScanner = .{ .para = para };
        scanner.next = scanner.scan();
        return scanner;
    }

    /// The next opportunity after `at`, or the end. Each round reads one codepoint.
    fn scan(scanner: *BreakScanner) u32 {
        const para = scanner.para;
        const length: u32 = @intCast(para.len);
        while (scanner.at < length) {
            const start = scanner.at;
            const end = codepoint_end(para, start, length);
            const result = scanner.state.step(uax14.decode(para[start..end]));
            scanner.state = result.state;
            scanner.at = end;
            if (start == 0 or is_space(para[start])) continue;
            if (is_space(para[start - 1]) or result.action.is_break()) return start;
        }
        return length;
    }

    /// The last opportunity at or before `cut` (0 for none); `next` is then the first after.
    fn last_at_or_before(scanner: *BreakScanner, cut: u32) u32 {
        assert(cut < scanner.para.len);
        // A line start before the last opportunity: read the paragraph again from its start.
        if (cut < scanner.previous) scanner.* = .init(scanner.para);
        while (scanner.next <= cut) {
            scanner.previous = scanner.next;
            scanner.next = scanner.scan();
        }
        return scanner.previous;
    }
};

/// The end of the last whole grapheme starting from `start` that does not pass `cut`.
fn last_grapheme_before(
    measure: MeasureText,
    label: metrics.LabelType,
    para: []const u8,
    start: u32,
    cut: u32,
    stop: u32,
) u32 {
    var at = start;
    while (at < cut and at < stop) {
        const next = next_grapheme_fit(measure, label, para, at, stop);
        if (next > cut) break;
        at = next;
    }
    return at;
}

/// The end of the grapheme starting at `position`, using cached `fit_from` zero-width probing
/// and `EmojiJoin` without calling `measure_text`.
fn next_grapheme_fit(
    measure: MeasureText,
    label: metrics.LabelType,
    para: []const u8,
    position: u32,
    stop: u32,
) u32 {
    var end = codepoint_end(para, position, stop);
    var join: EmojiJoin = .init(codepoint_at(para, position, stop));
    for (1..GRAPHEME_CODEPOINTS_MAX) |_| {
        if (end == stop) break;
        const next = codepoint_end(para, end, stop);
        const joins = join.take(codepoint_at(para, end, stop));
        if (!joins) {
            const fit = measure.fit_from(label, para, end, 0).?;
            if (fit.len < next - end) break;
        }
        end = next;
    }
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

/// Cached paragraph advance measurer for `fit_from` tests: shapes a paragraph once and answers
/// subsequent `fit_from` queries at any width from its cached cumulative advances.
const CachedFitMeasure = struct {
    shape_calls: u32 = 0,
    fit_calls: u32 = 0,
    measure_calls: u32 = 0,
    kern: bool = false,
    cached_ptr: ?[*]const u8 = null,
    cached_len: usize = 0,
    xs: [PARA_SHAPE_MAX]f32 = undefined,

    pub fn measure_text(m: *CachedFitMeasure, role: TextRole, bytes: []const u8) Size {
        m.measure_calls += 1;
        if (m.kern) {
            var km: KernMeasure = .{};
            return km.measure_text(role, bytes);
        }
        var tm: TestMeasure = .{};
        return tm.measure_text(role, bytes);
    }

    pub fn fit_from(
        m: *CachedFitMeasure,
        role: metrics.LabelType,
        bytes: []const u8,
        from_byte: usize,
        max_width: f32,
    ) context.FitResult {
        m.fit_calls += 1;
        if (from_byte >= bytes.len) return .{ .len = 0, .width = 0 };
        if (m.cached_ptr != bytes.ptr or m.cached_len != bytes.len) {
            m.shape_calls += 1;
            m.cached_ptr = bytes.ptr;
            m.cached_len = bytes.len;
            var at: usize = 0;
            while (at < bytes.len) {
                const end = codepoint_end(bytes, @intCast(at), @intCast(bytes.len));
                const w = if (m.kern) blk: {
                    var km: KernMeasure = .{};
                    break :blk km.measure_text(role.role, bytes[0..end]).width;
                } else blk: {
                    var tm: TestMeasure = .{};
                    break :blk tm.measure_text(role.role, bytes[0..end]).width;
                };
                for (at..end) |k| m.xs[k] = w;
                at = end;
            }
        }
        const x0: f32 = if (from_byte == 0) 0 else m.xs[from_byte - 1];
        const total_w = m.xs[bytes.len - 1];
        if (total_w - x0 <= max_width) {
            return .{ .len = bytes.len - from_byte, .width = total_w - x0 };
        }
        var best_len: usize = 0;
        var best_w: f32 = 0;
        var i: usize = from_byte;
        while (i < bytes.len) {
            const next = codepoint_end(bytes, @intCast(i), @intCast(bytes.len));
            const w = m.xs[next - 1] - x0;
            if (w > max_width) break;
            best_len = next - from_byte;
            best_w = w;
            i = next;
        }
        return .{ .len = best_len, .width = best_w };
    }
};

test "ymui text_wrap: fit_from matches uncached wrapping across widths and edge cases" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "the quick brown fox jumps over the lazy dog",
        "ab    cd   ef  ",
        "   ",
        "  ab cd ef",
        "   ab",
        "  abcdef",
        "ab cdefghi",
        "abcdefghij",
        "中文字符测试",
        "e\u{301}e\u{301}e\u{301}x",
        "\u{1f44d}\u{1f3fd}\u{1f468}\u{200d}\u{1f469}z",
        "x1\u{fe0f}\u{20e3}y",
        "hello 中文字符",
        "中文。中文「字符」",
        "well-known fact",
        "a/b/c/d $1,000.50",
        "مرحبا بالعالم",
        "שלום (עולם)",
        "नमस्ते दुनिया",
        "\u{1f44d}\u{1f3fd}\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}x",
        "abc שלום 中文 مرحبا 123",
    };
    const widths = [_]f32{ 0, 1, 2, 3, 4, 5, 7, 10, 19, 40 };

    var uncached_pieces: std.ArrayList(Piece) = .empty;
    defer uncached_pieces.deinit(gpa);
    var cached_pieces: std.ArrayList(Piece) = .empty;
    defer cached_pieces.deinit(gpa);

    var tm: TestMeasure = .{};
    var cm: CachedFitMeasure = .{};
    for (cases) |sample| {
        for (widths) |w| {
            uncached_pieces.clearRetainingCapacity();
            cached_pieces.clearRetainingCapacity();
            try wrap_plain(gpa, .of(&tm), sample, w, &uncached_pieces);
            try wrap_plain(gpa, .of(&cm), sample, w, &cached_pieces);
            try std.testing.expectEqualSlices(Piece, uncached_pieces.items, cached_pieces.items);
        }
    }

    // Verify kerning parity across spaces and split words (outside cross-line-end kerning).
    var km: KernMeasure = .{};
    var kcm: CachedFitMeasure = .{ .kern = true };
    const kern_cases = [_]struct { text: []const u8, width: f32 }{
        .{ .text = "ab ab ab", .width = 6 },
        .{ .text = "ab ab ab", .width = 5.25 },
        .{ .text = "ab ab ab", .width = 3.2 },
        .{ .text = "abababab", .width = 3 },
        .{ .text = "abababab", .width = 2 },
    };
    for (kern_cases) |c| {
        uncached_pieces.clearRetainingCapacity();
        cached_pieces.clearRetainingCapacity();
        try wrap_plain(gpa, .of(&km), c.text, c.width, &uncached_pieces);
        try wrap_plain(gpa, .of(&kcm), c.text, c.width, &cached_pieces);
        try std.testing.expectEqualSlices(Piece, uncached_pieces.items, cached_pieces.items);
    }
    // Cross-boundary kerning difference stays bounded by one kerning pair (0.25 cells here).
    const fit_sub = kcm.fit_from(.{ .role = .ui }, "ab ab ab", 3, 100);
    const exact_sub = km.measure_text(.ui, "ab ab").width;
    try std.testing.expect(@abs(fit_sub.width - exact_sub) <= 0.25);
}

test "ymui text_wrap: fit_from shapes once and reuses cache across resize widths" {
    const gpa = std.testing.allocator;
    const para = "The quick brown fox jumps over the lazy dog repeatedly during window resize.";
    var cm: CachedFitMeasure = .{};
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);

    for ([_]f32{ 12, 16, 20, 24, 30, 40, 60, 80 }) |w| {
        pieces.clearRetainingCapacity();
        try wrap_plain(gpa, .of(&cm), para, w, &pieces);
        try std.testing.expect(pieces.items.len >= 1);
    }
    try std.testing.expectEqual(@as(u32, 1), cm.shape_calls);
    try std.testing.expectEqual(@as(u32, 0), cm.measure_calls);
    try std.testing.expect(cm.fit_calls > 8);
}

test "ymui text_wrap: oversized paragraph past PARA_SHAPE_MAX falls back to incremental wrap" {
    const gpa = std.testing.allocator;
    const big = try gpa.alloc(u8, PARA_SHAPE_MAX + 64);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = if (i % 8 == 7) ' ' else 'a';

    var cm: CachedFitMeasure = .{};
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    try wrap_plain(gpa, .of(&cm), big, 20, &pieces);
    try std.testing.expect(pieces.items.len > 100);
    try std.testing.expectEqual(@as(u32, 0), cm.fit_calls);
    try std.testing.expect(cm.measure_calls > 0);
}
test "ymui text_wrap: CJK breaks between ideographs, never before closing punctuation" {
    try expect_wrap("hello 中|文字符", "hello 中文字符", 9);
    try expect_wrap("中|文。|中文", "中文。中文", 4);
    // An opening bracket stays with the ideograph after it.
    try expect_wrap("中文|「字|符」", "中文「字符」", 5);
}

test "ymui text_wrap: hyphens break after them; glue does not break" {
    try expect_wrap("well-|known|fact", "well-known fact", 6);
    try expect_wrap("x|10\u{a0}km", "x 10\u{a0}km", 6);
}

test "ymui text_wrap: Arabic, Hebrew and Devanagari words stay whole with their marks" {
    try expect_wrap("مرحبا|بالعالم", "مرحبا بالعالم", 7);
    try expect_wrap("שלום|עולם", "שלום עולם", 5);
    try expect_wrap(
        "नमस्ते|" ++ "दुनिया",
        "नमस्ते " ++ "दुनिया",
        7,
    );
    try expect_wrap("मरहबा|بِكُمْ", "मरहबा بِكُمْ", 6);
}

test "ymui text_wrap: emoji sequences stay whole between break opportunities" {
    const text = "\u{1f44d}\u{1f3fd}\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}x";
    try expect_wrap("\u{1f44d}\u{1f3fd}|\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}|x", text, 2);
}

test "ymui text_wrap: a break opportunity between two runs ends a word" {
    const gpa = std.testing.allocator;
    var measure_state: TestMeasure = .{};
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    const text = "中文**字符**";
    const runs = [_]Run{ .{ .start = 0, .len = 6 }, .{ .start = 8, .len = 6 } };
    try wrap(gpa, .of(&measure_state), text, &runs, 4, &pieces);
    try std.testing.expectEqualSlices(Piece, &.{
        .{ .start = 0, .end = 6 }, .{ .start = 8, .end = 14 },
    }, pieces.items);
}

test "ymui text_wrap: a mixed-script paragraph re-wraps in linear time on a width change" {
    const gpa = std.testing.allocator;
    const para = "中文字符测试 the quick brown fox " ++
        "שלום עולם مرحبا بالعالم " ++
        "नमस्ते दुनिया " ++
        "这是一个很长的句子，用来测试换行。" ++
        "well-known (example) 👍🏽👨‍👩‍👧 done.";
    var cm: CachedFitMeasure = .{};
    var tm: TestMeasure = .{};
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    var expected: std.ArrayList(Piece) = .empty;
    defer expected.deinit(gpa);
    for ([_]f32{ 6, 9, 12, 16, 20, 24, 30, 40, 60, 80 }) |w| {
        pieces.clearRetainingCapacity();
        expected.clearRetainingCapacity();
        const before = cm.fit_calls;
        try wrap_plain(gpa, .of(&cm), para, w, &pieces);
        // A line asks where it ends and whether the unit at its end fits alone; a unit wider
        // than the width asks once more for its last grapheme.
        try std.testing.expect(cm.fit_calls - before <= 3 * pieces.items.len + 1);
        try wrap_plain(gpa, .of(&tm), para, w, &expected);
        try std.testing.expectEqualSlices(Piece, expected.items, pieces.items);
    }
    try std.testing.expectEqual(@as(u32, 1), cm.shape_calls);
    try std.testing.expectEqual(@as(u32, 0), cm.measure_calls);
}

test "ymui text_wrap: the bidi and line break tests run with the wrap" {
    _ = bidi;
    _ = uax14;
}
