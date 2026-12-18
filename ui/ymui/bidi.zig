//! Bidirectional text after the Unicode bidirectional algorithm (UAX #9): the embedding level
//! of each codepoint of one paragraph, the runs of one level in visual order, and the mirrored
//! form of a bracket on a right-to-left level.
//!
//! `Paragraph` is the caller's scratch: fixed arrays, so a resolve never allocates. A paragraph
//! with no right-to-left letter, Arabic digit or explicit control in an automatic or
//! left-to-right base takes a fast path: one pass over the bytes (a vector scan while they are
//! ASCII) and one run at level 0, with no per-codepoint arrays.
//!
//! The algorithm follows the rules P2 to P3, X1 to X10 (with isolating run sequences linked
//! through their isolates), W1 to W7, N0 (bracket pairs) to N2, I1 to I2, L1 and L2. The class
//! table covers the scripts the interface shows; an unlisted codepoint is left-to-right.

const std = @import("std");
const uax14 = @import("uax14.zig");

const assert = std.debug.assert;

/// The codepoints of one paragraph the full algorithm reads; a longer one is `error.TooLong`.
pub const CODEPOINTS_MAX: u32 = 4096;
/// The deepest explicit embedding level (BD2).
pub const DEPTH_MAX: u8 = 125;
/// The level runs of one paragraph.
pub const RUNS_MAX: u32 = 1024;
/// The open brackets N0 tracks at once (BD16).
pub const BRACKET_DEPTH_MAX: u32 = 63;
/// The bracket pairs of one isolating run sequence N0 resolves.
pub const BRACKET_PAIRS_MAX: u32 = 256;

const NONE: u32 = std.math.maxInt(u32);

pub const Error = error{ TooLong, TooManyRuns };

/// A bidirectional character type.
pub const Class = enum(u8) {
    l,
    r,
    al,
    en,
    es,
    et,
    an,
    cs,
    nsm,
    bn,
    b,
    s,
    ws,
    on,
    lre,
    lro,
    rle,
    rlo,
    pdf,
    lri,
    rli,
    fsi,
    pdi,
};

pub const Direction = enum(u1) {
    ltr,
    rtl,

    pub fn level(direction: Direction) u8 {
        return switch (direction) {
            .ltr => 0,
            .rtl => 1,
        };
    }
};

/// The paragraph direction: from its first strong letter, or set.
pub const BaseDirection = enum { auto, ltr, rtl };

/// The bytes `[start, end)` at one embedding level.
pub const Run = struct {
    start: u32,
    end: u32,
    level: u8,

    pub fn direction(run: Run) Direction {
        return if (run.level % 2 == 1) .rtl else .ltr;
    }
};

pub const Paragraph = struct {
    text: []const u8 = "",
    base: Direction = .ltr,
    /// The codepoints the full algorithm read; 0 after the fast path.
    count: u32 = 0,
    codepoints: [CODEPOINTS_MAX]u21 = undefined,
    /// The byte offset of each codepoint, and the text length after the last.
    offsets: [CODEPOINTS_MAX + 1]u32 = undefined,
    original: [CODEPOINTS_MAX]Class = undefined,
    /// The type as the rules resolve it; `.bn` marks a codepoint that X9 removes.
    types: [CODEPOINTS_MAX]Class = undefined,
    levels: [CODEPOINTS_MAX]u8 = undefined,
    /// The matching PDI of a valid isolate initiator, else `NONE`.
    links: [CODEPOINTS_MAX]u32 = undefined,
    /// The codepoints that X9 keeps, in text order.
    order: [CODEPOINTS_MAX]u32 = undefined,
    /// The codepoints of the isolating run sequence being resolved.
    sequence: [CODEPOINTS_MAX]u32 = undefined,
    /// The length of `order`.
    kept: u32 = 0,
    /// The level runs, as ranges of `order`.
    run_starts: [RUNS_MAX]u32 = undefined,
    run_ends: [RUNS_MAX]u32 = undefined,

    pub const empty: Paragraph = .{};

    /// Resolves the levels of `text`, one paragraph. `text` must outlive the paragraph's use.
    pub fn resolve(paragraph: *Paragraph, text: []const u8, base: BaseDirection) Error!void {
        assert(text.len <= std.math.maxInt(u32));
        paragraph.text = text;
        paragraph.count = 0;
        paragraph.base = .ltr;
        switch (base) {
            .auto, .ltr => if (is_ltr_only(text)) return,
            .rtl => {},
        }
        try paragraph.decode();
        const count = paragraph.count;
        paragraph.base = switch (base) {
            .ltr => .ltr,
            .rtl => .rtl,
            .auto => paragraph.first_strong(0, count, false) orelse .ltr,
        };
        paragraph.explicit();
        try paragraph.resolve_sequences();
        paragraph.reset_whitespace();
    }

    pub fn base_level(paragraph: *const Paragraph) u8 {
        return paragraph.base.level();
    }

    /// The level of the codepoint that holds byte `offset`.
    pub fn level_at(paragraph: *const Paragraph, offset: u32) u8 {
        if (paragraph.count == 0) return paragraph.base_level();
        const offsets = paragraph.offsets[0..paragraph.count];
        const after = std.sort.upperBound(u32, offsets, offset, order_u32);
        if (after == 0) return paragraph.base_level();
        return paragraph.levels[after - 1];
    }

    /// The runs of one level in visual order, left to right, in `out` (rule L2).
    pub fn visual_runs(paragraph: *const Paragraph, out: []Run) Error![]Run {
        const length: u32 = @intCast(paragraph.text.len);
        if (length == 0) return out[0..0];
        if (out.len == 0) return error.TooManyRuns;
        if (paragraph.count == 0) {
            out[0] = .{ .start = 0, .end = length, .level = paragraph.base_level() };
            return out[0..1];
        }
        var runs: u32 = 0;
        var level_max: u8 = 0;
        var level_min: u8 = std.math.maxInt(u8);
        for (0..paragraph.count) |index| {
            const level = paragraph.levels[index];
            const start = paragraph.offsets[index];
            if (runs > 0 and out[runs - 1].level == level) continue;
            if (runs == out.len) return error.TooManyRuns;
            if (runs > 0) out[runs - 1].end = start;
            out[runs] = .{ .start = start, .end = length, .level = level };
            runs += 1;
            level_max = @max(level_max, level);
            level_min = @min(level_min, level);
        }
        const result = out[0..runs];
        const lowest_odd = level_min | 1;
        var level = level_max;
        while (level >= lowest_odd) : (level -= 1) {
            var start: usize = 0;
            while (start < result.len) {
                if (result[start].level < level) {
                    start += 1;
                    continue;
                }
                var end = start;
                while (end < result.len and result[end].level >= level) end += 1;
                std.mem.reverse(Run, result[start..end]);
                start = end;
            }
            if (level == 0) break;
        }
        return result;
    }

    fn decode(paragraph: *Paragraph) Error!void {
        const text = paragraph.text;
        var at: u32 = 0;
        var count: u32 = 0;
        while (at < text.len) {
            if (count == CODEPOINTS_MAX) return error.TooLong;
            const end = uax14.codepoint_end(text, at);
            const codepoint = uax14.decode(text[at..end]);
            paragraph.codepoints[count] = codepoint;
            paragraph.offsets[count] = at;
            paragraph.original[count] = class_of(codepoint);
            count += 1;
            at = end;
        }
        paragraph.offsets[count] = at;
        paragraph.count = count;
    }

    /// The direction of the first strong letter in `[start, stop)`, past isolates (P2). With
    /// `isolate`, the scan ends at the PDI that closes the isolate it starts in.
    fn first_strong(
        paragraph: *const Paragraph,
        start: u32,
        stop: u32,
        isolate: bool,
    ) ?Direction {
        var depth: u32 = 0;
        for (paragraph.original[start..stop]) |class| switch (class) {
            .l => if (depth == 0) return .ltr,
            .r, .al => if (depth == 0) return .rtl,
            .lri, .rli, .fsi => depth += 1,
            .pdi => if (depth > 0) {
                depth -= 1;
            } else if (isolate) return null,
            .b => return null,
            else => {},
        };
        return null;
    }

    const Override = enum { none, ltr, rtl };

    const Entry = struct {
        level: u8,
        override: Override,
        isolate: bool,
        initiator: u32,
    };

    /// Rules X1 to X8: the explicit levels and the removed codepoints.
    fn explicit(paragraph: *Paragraph) void {
        const count = paragraph.count;
        var stack: [DEPTH_MAX + 2]Entry = undefined;
        var depth: u32 = 1;
        stack[0] = .{
            .level = paragraph.base_level(),
            .override = .none,
            .isolate = false,
            .initiator = NONE,
        };
        var overflow_isolate: u32 = 0;
        var overflow_embedding: u32 = 0;
        var valid_isolate: u32 = 0;
        for (0..count) |index| {
            const class = paragraph.original[index];
            paragraph.links[index] = NONE;
            const top = stack[depth - 1];
            switch (class) {
                .rle, .lre, .rlo, .lro => {
                    paragraph.levels[index] = top.level;
                    paragraph.types[index] = .bn;
                    const level = next_level(top.level, class == .rle or class == .rlo);
                    const room = overflow_isolate == 0 and overflow_embedding == 0;
                    if (level <= DEPTH_MAX and room) {
                        stack[depth] = .{
                            .level = level,
                            .override = switch (class) {
                                .rlo => .rtl,
                                .lro => .ltr,
                                else => .none,
                            },
                            .isolate = false,
                            .initiator = NONE,
                        };
                        depth += 1;
                    } else if (overflow_isolate == 0) {
                        overflow_embedding += 1;
                    }
                },
                .rli, .lri, .fsi => {
                    paragraph.levels[index] = top.level;
                    paragraph.types[index] = override_type(top.override, class);
                    const rtl = switch (class) {
                        .rli => true,
                        .lri => false,
                        else => paragraph.first_strong(@intCast(index + 1), count, true) == .rtl,
                    };
                    const level = next_level(top.level, rtl);
                    const room = overflow_isolate == 0 and overflow_embedding == 0;
                    if (level <= DEPTH_MAX and room) {
                        valid_isolate += 1;
                        stack[depth] = .{
                            .level = level,
                            .override = .none,
                            .isolate = true,
                            .initiator = @intCast(index),
                        };
                        depth += 1;
                    } else {
                        overflow_isolate += 1;
                    }
                },
                .pdi => {
                    if (overflow_isolate > 0) {
                        overflow_isolate -= 1;
                    } else if (valid_isolate > 0) {
                        overflow_embedding = 0;
                        // A valid isolate is on the stack: the loop ends at it.
                        while (!stack[depth - 1].isolate) depth -= 1;
                        paragraph.links[stack[depth - 1].initiator] = @intCast(index);
                        depth -= 1;
                        valid_isolate -= 1;
                    }
                    const outer = stack[depth - 1];
                    paragraph.levels[index] = outer.level;
                    paragraph.types[index] = override_type(outer.override, class);
                },
                .pdf => {
                    if (overflow_isolate > 0) {
                        // The PDF closes an embedding inside an overflow isolate.
                    } else if (overflow_embedding > 0) {
                        overflow_embedding -= 1;
                    } else if (!top.isolate and depth >= 2) {
                        depth -= 1;
                    }
                    paragraph.levels[index] = stack[depth - 1].level;
                    paragraph.types[index] = .bn;
                },
                .b => {
                    paragraph.levels[index] = paragraph.base_level();
                    paragraph.types[index] = .b;
                },
                .bn => {
                    paragraph.levels[index] = top.level;
                    paragraph.types[index] = .bn;
                },
                else => {
                    paragraph.levels[index] = top.level;
                    paragraph.types[index] = override_type(top.override, class);
                },
            }
        }
    }

    /// Rule X10: the level runs, linked through isolates into sequences, each resolved by the
    /// weak, neutral and implicit rules. A removed codepoint takes the level before it.
    fn resolve_sequences(paragraph: *Paragraph) Error!void {
        const count = paragraph.count;
        var kept: u32 = 0;
        for (0..count) |index| {
            if (paragraph.types[index] == .bn) continue;
            paragraph.order[kept] = @intCast(index);
            kept += 1;
        }
        paragraph.kept = kept;
        const order = paragraph.order[0..kept];
        var runs: u32 = 0;
        for (order, 0..) |index, position| {
            const level = paragraph.levels[index];
            if (runs > 0 and paragraph.levels[order[position - 1]] == level) continue;
            if (runs == RUNS_MAX) return error.TooManyRuns;
            if (runs > 0) paragraph.run_ends[runs - 1] = @intCast(position);
            paragraph.run_starts[runs] = @intCast(position);
            runs += 1;
        }
        if (runs > 0) paragraph.run_ends[runs - 1] = kept;
        var visited: [RUNS_MAX]bool = @splat(false);
        for (0..runs) |first_run| {
            if (visited[first_run]) continue;
            var length: u32 = 0;
            var run: u32 = @intCast(first_run);
            var last_run = run;
            // Each round takes a run not visited before.
            for (0..runs) |_| {
                visited[run] = true;
                last_run = run;
                const start = paragraph.run_starts[run];
                const end = paragraph.run_ends[run];
                for (order[start..end]) |index| {
                    paragraph.sequence[length] = index;
                    length += 1;
                }
                const last = order[end - 1];
                const link = switch (paragraph.original[last]) {
                    .lri, .rli, .fsi => paragraph.links[last],
                    else => NONE,
                };
                if (link == NONE) break;
                const position = std.sort.lowerBound(u32, order, link, order_u32);
                assert(position < kept and order[position] == link);
                const next = std.sort.upperBound(
                    u32,
                    paragraph.run_starts[0..runs],
                    @as(u32, @intCast(position)),
                    order_u32,
                ) - 1;
                if (visited[next]) break;
                run = @intCast(next);
            }
            paragraph.resolve_sequence(
                length,
                paragraph.run_starts[first_run],
                paragraph.run_ends[last_run],
            );
        }
        // I1, I2: run after all isolating run sequences finish W1-W7/N0-N2 so X10 sos/eos
        // read the original explicit levels.
        for (order) |index| {
            const even = paragraph.levels[index] % 2 == 0;
            switch (paragraph.types[index]) {
                .r => if (even) {
                    paragraph.levels[index] += 1;
                },
                .an, .en => paragraph.levels[index] += if (even) 2 else 1,
                .l => if (!even) {
                    paragraph.levels[index] += 1;
                },
                else => {},
            }
        }
        var previous = paragraph.base_level();
        for (0..count) |index| {
            if (paragraph.types[index] == .bn) {
                paragraph.levels[index] = previous;
            } else {
                previous = paragraph.levels[index];
            }
        }
    }

    /// The weak (W1 to W7) and neutral (N0 to N2) rules on the sequence in `sequence[0..length]`,
    /// which starts at `order[first]` and ends before `order[end]`.
    fn resolve_sequence(paragraph: *Paragraph, length: u32, first: u32, end: u32) void {
        assert(length > 0);
        const sequence = paragraph.sequence[0..length];
        const types = &paragraph.types;
        const level = paragraph.levels[sequence[0]];
        const before_level = if (first > 0)
            paragraph.levels[paragraph.order[first - 1]]
        else
            paragraph.base_level();
        const last = sequence[length - 1];
        const after_level = switch (paragraph.original[last]) {
            .lri, .rli, .fsi => paragraph.base_level(),
            else => if (end < paragraph.kept)
                paragraph.levels[paragraph.order[end]]
            else
                paragraph.base_level(),
        };
        const sos = level_class(@max(level, before_level));
        const eos = level_class(@max(level, after_level));
        // W1: a mark takes the type before it; after an isolate control it is neutral.
        var previous = sos;
        for (sequence) |index| {
            if (types[index] == .nsm) types[index] = switch (previous) {
                .lri, .rli, .fsi, .pdi => .on,
                else => previous,
            };
            previous = types[index];
        }
        // W2, W3: a European digit after Arabic letters is an Arabic digit; AL is R.
        var strong = sos;
        for (sequence) |index| {
            switch (types[index]) {
                .l, .r => strong = types[index],
                .al => {
                    strong = .al;
                    types[index] = .r;
                },
                .en => if (strong == .al) {
                    types[index] = .an;
                },
                else => {},
            }
        }
        // W4: one separator between two digits of one kind joins them.
        if (length >= 3) for (1..length - 1) |position| {
            const before = types[sequence[position - 1]];
            const after = types[sequence[position + 1]];
            const index = sequence[position];
            switch (types[index]) {
                .es => if (before == .en and after == .en) {
                    types[index] = .en;
                },
                .cs => if (before == after and (before == .en or before == .an)) {
                    types[index] = before;
                },
                else => {},
            }
        };
        // W5: terminators next to a European digit join it. W6: other separators are neutral.
        var position: u32 = 0;
        while (position < length) {
            if (types[sequence[position]] != .et) {
                position += 1;
                continue;
            }
            var stop = position;
            while (stop < length and types[sequence[stop]] == .et) stop += 1;
            const before_en = position > 0 and types[sequence[position - 1]] == .en;
            const after_en = stop < length and types[sequence[stop]] == .en;
            if (before_en or after_en) {
                for (sequence[position..stop]) |index| types[index] = .en;
            }
            position = stop;
        }
        for (sequence) |index| switch (types[index]) {
            .es, .et, .cs => types[index] = .on,
            else => {},
        };
        // W7: a European digit after left-to-right letters is left-to-right.
        strong = sos;
        for (sequence) |index| switch (types[index]) {
            .l, .r => strong = types[index],
            .en => if (strong == .l) {
                types[index] = .l;
            },
            else => {},
        };
        const embedding = level_class(level);
        paragraph.resolve_brackets(sequence, sos, embedding);
        // N1, N2: neutrals between two of one direction take it; others the embedding's.
        position = 0;
        while (position < length) {
            if (!is_neutral(types[sequence[position]])) {
                position += 1;
                continue;
            }
            var stop = position;
            while (stop < length and is_neutral(types[sequence[stop]])) stop += 1;
            const before = if (position == 0) sos else strong_of(types[sequence[position - 1]]);
            const after = if (stop == length) eos else strong_of(types[sequence[stop]]);
            const resolved = if (before == after) before else embedding;
            for (sequence[position..stop]) |index| types[index] = resolved;
            position = stop;
        }
    }

    /// Rule N0: a bracket pair takes the direction of the strong letters inside it.
    fn resolve_brackets(
        paragraph: *Paragraph,
        sequence: []const u32,
        sos: Class,
        embedding: Class,
    ) void {
        const types = &paragraph.types;
        var closers: [BRACKET_DEPTH_MAX]u21 = undefined;
        var openers: [BRACKET_DEPTH_MAX]u32 = undefined;
        var open: u32 = 0;
        var pairs: [BRACKET_PAIRS_MAX][2]u32 = undefined;
        var pair_count: u32 = 0;
        scan: for (sequence, 0..) |index, position| {
            if (types[index] != .on) continue;
            const codepoint = paragraph.codepoints[index];
            if (closing_bracket(codepoint)) |closer| {
                // BD16: a stack overflow ends the scan.
                if (open == BRACKET_DEPTH_MAX) break :scan;
                closers[open] = closer;
                openers[open] = @intCast(position);
                open += 1;
            } else if (is_closing_bracket(codepoint)) {
                var depth = open;
                while (depth > 0) {
                    depth -= 1;
                    if (closers[depth] != codepoint) continue;
                    if (pair_count == BRACKET_PAIRS_MAX) break :scan;
                    pairs[pair_count] = .{ openers[depth], @intCast(position) };
                    pair_count += 1;
                    open = depth;
                    break;
                }
            }
        }
        const found = pairs[0..pair_count];
        std.mem.sort([2]u32, found, {}, opener_before);
        const opposite: Class = if (embedding == .l) .r else .l;
        for (found) |pair| {
            var inside_embedding = false;
            var inside_opposite = false;
            for (sequence[pair[0] + 1 .. pair[1]]) |index| {
                const class = strong_or_null(types[index]) orelse continue;
                if (class == embedding) inside_embedding = true else inside_opposite = true;
            }
            const resolved: Class = if (inside_embedding)
                embedding
            else if (inside_opposite) side: {
                var context = sos;
                var back = pair[0];
                while (back > 0) {
                    back -= 1;
                    if (strong_or_null(types[sequence[back]])) |class| {
                        context = class;
                        break;
                    }
                }
                break :side if (context == opposite) opposite else embedding;
            } else continue;
            for (pair) |bracket| {
                types[sequence[bracket]] = resolved;
                // A mark after a bracket takes its new type.
                for (sequence[bracket + 1 ..]) |index| {
                    if (paragraph.original[index] != .nsm) break;
                    types[index] = resolved;
                }
            }
        }
    }

    /// Rule L1: separators, and the spaces and isolate controls before them or at the end of
    /// the paragraph, go to the paragraph level.
    fn reset_whitespace(paragraph: *Paragraph) void {
        const base = paragraph.base_level();
        var trailing = true;
        var index = paragraph.count;
        while (index > 0) {
            index -= 1;
            switch (paragraph.original[index]) {
                .b, .s => {
                    paragraph.levels[index] = base;
                    trailing = true;
                },
                .ws, .lri, .rli, .fsi, .pdi, .bn, .lre, .rle, .lro, .rlo, .pdf => if (trailing) {
                    paragraph.levels[index] = base;
                },
                else => trailing = false,
            }
        }
    }
};

fn order_u32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

fn opener_before(_: void, a: [2]u32, b: [2]u32) bool {
    return a[0] < b[0];
}

fn next_level(level: u8, rtl: bool) u8 {
    return if (rtl) (level + 1) | 1 else (level + 2) & ~@as(u8, 1);
}

fn override_type(override: Paragraph.Override, class: Class) Class {
    return switch (override) {
        .none => class,
        .ltr => .l,
        .rtl => .r,
    };
}

fn level_class(level: u8) Class {
    return if (level % 2 == 1) .r else .l;
}

fn is_neutral(class: Class) bool {
    return switch (class) {
        .b, .s, .ws, .on, .lri, .rli, .fsi, .pdi => true,
        else => false,
    };
}

/// The direction a resolved non-neutral type counts as: digits count as right-to-left.
fn strong_of(class: Class) Class {
    return if (class == .l) .l else .r;
}

fn strong_or_null(class: Class) ?Class {
    return switch (class) {
        .l => .l,
        .r, .al, .en, .an => .r,
        else => null,
    };
}

/// True when no codepoint of `text` can take a right-to-left level in a left-to-right
/// paragraph: no right-to-left letter, Arabic digit or explicit control. ASCII bytes go 16 at
/// a time.
pub fn is_ltr_only(text: []const u8) bool {
    const lanes = 16;
    const Chunk = @Vector(lanes, u8);
    const high: Chunk = @splat(0x80);
    var at: usize = 0;
    while (at + lanes <= text.len) : (at += lanes) {
        const chunk: Chunk = text[at..][0..lanes].*;
        if (@reduce(.Or, chunk >= high)) break;
    }
    while (at < text.len) {
        if (text[at] < 0x80) {
            at += 1;
            continue;
        }
        const end = uax14.codepoint_end(text, @intCast(at));
        switch (class_of(uax14.decode(text[at..end]))) {
            .r, .al, .an, .lre, .lro, .rle, .rlo, .pdf, .lri, .rli, .fsi, .pdi => return false,
            else => {},
        }
        at = end;
    }
    return true;
}

/// The closing bracket that pairs with the opening bracket `codepoint` (BD14), else null.
fn closing_bracket(codepoint: u21) ?u21 {
    return switch (codepoint) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        0x2045, 0x207d, 0x208d, 0x2308, 0x230a, 0x2329 => codepoint + 1,
        0x3008, 0x300a, 0x300c, 0x300e, 0x3010, 0x3014, 0x3016, 0x3018, 0x301a => codepoint + 1,
        0xfe59, 0xfe5b, 0xfe5d, 0xff08, 0xff5b, 0xff5f => codepoint + 1,
        0xff3b => 0xff3d,
        0xff62 => 0xff63,
        else => null,
    };
}

fn is_closing_bracket(codepoint: u21) bool {
    return switch (codepoint) {
        ')', ']', '}' => true,
        0x2046, 0x207e, 0x208e, 0x2309, 0x230b, 0x232a => true,
        0x3009, 0x300b, 0x300d, 0x300f, 0x3011, 0x3015, 0x3017, 0x3019, 0x301b => true,
        0xfe5a, 0xfe5c, 0xfe5e, 0xff09, 0xff3d, 0xff5d, 0xff60, 0xff63 => true,
        else => false,
    };
}

/// The mirrored glyph of `codepoint` (Bidi_Mirroring_Glyph) for the paired and comparison
/// brackets, else null.
pub fn mirror(codepoint: u21) ?u21 {
    return switch (codepoint) {
        '(' => ')',
        ')' => '(',
        '[' => ']',
        ']' => '[',
        '{' => '}',
        '}' => '{',
        '<' => '>',
        '>' => '<',
        0xab => 0xbb,
        0xbb => 0xab,
        0x2039 => 0x203a,
        0x203a => 0x2039,
        0x2264 => 0x2265,
        0x2265 => 0x2264,
        0x2045, 0x207d, 0x208d, 0x2308, 0x230a, 0x2329 => codepoint + 1,
        0x2046, 0x207e, 0x208e, 0x2309, 0x230b, 0x232a => codepoint - 1,
        0x3008, 0x300a, 0x300c, 0x300e, 0x3010, 0x3014, 0x3016, 0x3018, 0x301a => codepoint + 1,
        0x3009, 0x300b, 0x300d, 0x300f, 0x3011, 0x3015, 0x3017, 0x3019, 0x301b => codepoint - 1,
        0xff08, 0xff5b, 0xff5f => codepoint + 1,
        0xff09, 0xff5d, 0xff60 => codepoint - 1,
        0xff1c => 0xff1e,
        0xff1e => 0xff1c,
        0xff3b => 0xff3d,
        0xff3d => 0xff3b,
        else => null,
    };
}

/// The codepoint that draws for `codepoint` at `level` (rule L4): a mirrored bracket on a
/// right-to-left level.
pub fn display_codepoint(codepoint: u21, level: u8) u21 {
    if (level % 2 == 0) return codepoint;
    return mirror(codepoint) orelse codepoint;
}

const ASCII_CLASSES: [128]Class = table: {
    var table: [128]Class = @splat(.on);
    for (0..0x09) |index| table[index] = .bn;
    for (0x0e..0x1c) |index| table[index] = .bn;
    table[0x09] = .s;
    table[0x0a] = .b;
    table[0x0b] = .s;
    table[0x0c] = .ws;
    table[0x0d] = .b;
    table[0x1c] = .b;
    table[0x1d] = .b;
    table[0x1e] = .b;
    table[0x1f] = .s;
    table[' '] = .ws;
    table['#'] = .et;
    table['$'] = .et;
    table['%'] = .et;
    table['+'] = .es;
    table[','] = .cs;
    table['-'] = .es;
    table['.'] = .cs;
    table['/'] = .cs;
    table[':'] = .cs;
    for ('0'..'9' + 1) |index| table[index] = .en;
    for ('A'..'Z' + 1) |index| table[index] = .l;
    for ('a'..'z' + 1) |index| table[index] = .l;
    table[0x7f] = .bn;
    break :table table;
};

/// The bidirectional type of `codepoint`.
pub fn class_of(codepoint: u21) Class {
    if (codepoint < 0x80) return ASCII_CLASSES[codepoint];
    return switch (codepoint) {
        0x85 => .b,
        0x80...0x84, 0x86...0x9f, 0xad => .bn,
        0xa0 => .cs,
        0xa2...0xa5, 0xb0, 0xb1 => .et,
        0xb2, 0xb3, 0xb9 => .en,
        0xa1, 0xa6...0xa9, 0xab, 0xac, 0xae, 0xaf, 0xb4, 0xb6...0xb8, 0xbb...0xbf => .on,
        0xd7, 0xf7 => .on,
        0x0300...0x036f, 0x0483...0x0489 => .nsm,
        // Hebrew.
        0x0591...0x05bd, 0x05bf, 0x05c1, 0x05c2, 0x05c4, 0x05c5, 0x05c7 => .nsm,
        0x0590, 0x05be, 0x05c0, 0x05c3, 0x05c6, 0x05c8...0x05ff => .r,
        // Arabic.
        0x0600...0x0605, 0x0660...0x0669, 0x066b, 0x066c, 0x06dd, 0x0890, 0x0891 => .an,
        0x08e2 => .an,
        0x0606, 0x0607, 0x060e, 0x060f, 0x06de, 0x06e9 => .on,
        0x0609, 0x060a, 0x066a => .et,
        0x060c => .cs,
        0x0610...0x061a, 0x064b...0x065f, 0x0670, 0x06d6...0x06dc, 0x06df...0x06e4 => .nsm,
        0x06e7, 0x06e8, 0x06ea...0x06ed => .nsm,
        0x06f0...0x06f9 => .en,
        0x0711, 0x0730...0x074a, 0x07a6...0x07b0, 0x07eb...0x07f3, 0x07fd => .nsm,
        0x0816...0x0819, 0x081b...0x0823, 0x0825...0x0827, 0x0829...0x082d => .nsm,
        0x0859...0x085b, 0x0898...0x089f, 0x08ca...0x08e1, 0x08e3...0x08ff => .nsm,
        0x0608, 0x060b, 0x060d, 0x061b...0x064a, 0x066d...0x066f, 0x0671...0x06d5 => .al,
        0x06e5, 0x06e6, 0x06ee, 0x06ef, 0x06fa...0x070d, 0x070f...0x0710, 0x0712...0x072f => .al,
        0x074b...0x07a5, 0x07b1...0x07bf, 0x0860...0x088f, 0x0892...0x0897 => .al,
        0x08a0...0x08c9 => .al,
        0x07c0...0x07ea, 0x07f4...0x07fc, 0x07fe...0x0815, 0x081a, 0x0824, 0x0828 => .r,
        0x082e...0x0858, 0x085c...0x085f => .r,
        // Devanagari and the Indic scripts: the non-spacing signs.
        0x0900...0x0902, 0x093a, 0x093c, 0x0941...0x0948, 0x094d, 0x0951...0x0957 => .nsm,
        0x0962, 0x0963, 0x0981, 0x09bc, 0x09c1...0x09c4, 0x09cd, 0x09e2, 0x09e3 => .nsm,
        0x0a01, 0x0a02, 0x0a3c, 0x0a41...0x0a51, 0x0a70, 0x0a71, 0x0a75 => .nsm,
        0x0a81, 0x0a82, 0x0abc, 0x0ac1...0x0ac8, 0x0acd, 0x0ae2, 0x0ae3 => .nsm,
        0x0b01, 0x0b3c, 0x0b3f, 0x0b41...0x0b44, 0x0b4d, 0x0b55, 0x0b56 => .nsm,
        0x0bc0, 0x0bcd, 0x0c3e...0x0c40, 0x0c46...0x0c56, 0x0cbc, 0x0ccc, 0x0ccd => .nsm,
        0x0d41...0x0d44, 0x0d4d, 0x0dca, 0x0dd2...0x0dd6 => .nsm,
        0x0e31, 0x0e34...0x0e3a, 0x0e47...0x0e4e, 0x0eb1, 0x0eb4...0x0ebc, 0x0ec8...0x0ece => .nsm,
        0x0e3f => .et,
        0x1ab0...0x1aff, 0x1dc0...0x1dff => .nsm,
        // General punctuation and the explicit controls.
        0x1680, 0x2000...0x200a, 0x2028, 0x205f, 0x3000 => .ws,
        0x200b...0x200d, 0x2060...0x2064, 0x206a...0x206f, 0xfeff => .bn,
        0x200e => .l,
        0x200f => .r,
        0x2029 => .b,
        0x202a => .lre,
        0x202b => .rle,
        0x202c => .pdf,
        0x202d => .lro,
        0x202e => .rlo,
        0x2066 => .lri,
        0x2067 => .rli,
        0x2068 => .fsi,
        0x2069 => .pdi,
        0x202f, 0x2044 => .cs,
        0x2030...0x2034, 0x20a0...0x20cf, 0x2213 => .et,
        0x2070, 0x2074...0x2079, 0x2080...0x2089, 0x2488...0x249b => .en,
        0x207a, 0x207b, 0x208a, 0x208b, 0x2212 => .es,
        0x2010...0x2027, 0x2035...0x2043, 0x2045...0x205e, 0x207c...0x207e, 0x208c...0x208e => .on,
        0x20d0...0x20f0 => .nsm,
        0x2100...0x2101, 0x2103...0x2106, 0x2108, 0x2109, 0x2114, 0x2116...0x2118 => .on,
        0x211e...0x2123, 0x2125, 0x2127, 0x2129, 0x2190...0x2211, 0x2214...0x2335 => .on,
        0x237b...0x2394, 0x2396...0x2487, 0x24ea...0x26ab, 0x26ad...0x27ff => .on,
        0x2900...0x2b73, 0x2b76...0x2bff, 0x2e00...0x2e5d, 0x2e80...0x2fff => .on,
        0x3001...0x3004, 0x3008...0x3020, 0x3030, 0x303d...0x303f, 0x309b, 0x309c => .on,
        0x30a0, 0x30fb, 0xa490...0xa4c6, 0xfd3e, 0xfd3f => .on,
        0x302a...0x302d, 0x3099, 0x309a => .nsm,
        // Presentation forms.
        0xfb1d, 0xfb1f...0xfb28, 0xfb2a...0xfb4f => .r,
        0xfb1e, 0xfe00...0xfe0f, 0xfe20...0xfe2f => .nsm,
        0xfb29, 0xfe62, 0xfe63, 0xff0b, 0xff0d => .es,
        0xfb50...0xfd3d, 0xfd40...0xfdcf, 0xfdf0...0xfdff, 0xfe70...0xfefe => .al,
        0xfe10...0xfe19, 0xfe30...0xfe4f, 0xfe51, 0xfe54, 0xfe56...0xfe5e, 0xfe60, 0xfe61 => .on,
        0xfe64...0xfe66, 0xfe68, 0xfe6b, 0xff01, 0xff02, 0xff06...0xff0a, 0xff1b...0xff20 => .on,
        0xff3b...0xff40, 0xff5b...0xff65, 0xffe2...0xffe4, 0xffe8...0xffee, 0xfff9...0xfffd => .on,
        0xfe50, 0xfe52, 0xfe55, 0xff0c, 0xff0e, 0xff0f, 0xff1a => .cs,
        0xfe5f, 0xfe69, 0xfe6a, 0xff03...0xff05, 0xffe0, 0xffe1, 0xffe5, 0xffe6 => .et,
        0xff10...0xff19 => .en,
        // Right-to-left scripts outside the basic plane.
        0x10d30...0x10d39, 0x10e60...0x10e7e => .an,
        0x10800...0x10d2f, 0x10d3a...0x10e5f, 0x10e7f...0x10fff, 0x1e800...0x1edff => .r,
        0x1ef00...0x1efff => .r,
        0x1ee00...0x1eeff => .al,
        // Emoji and symbols are neutral.
        0x1f000...0x1f0ff, 0x1f10b...0x1f10f, 0x1f12f, 0x1f16a...0x1f16f, 0x1f260...0x1faff => .on,
        0x1f100...0x1f10a => .en,
        0xe0001, 0xe0020...0xe007f => .bn,
        0xe0100...0xe01ef => .nsm,
        else => .l,
    };
}

/// The visual runs of `text`, each as `bytes@level`, joined by `|`.
fn expect_visual(expected: []const u8, text: []const u8, base: BaseDirection) !void {
    const gpa = std.testing.allocator;
    const paragraph = try gpa.create(Paragraph);
    defer gpa.destroy(paragraph);
    paragraph.* = .empty;
    try paragraph.resolve(text, base);
    var runs: [16]Run = undefined;
    const visual = try paragraph.visual_runs(&runs);
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    for (visual, 0..) |run, index| {
        if (index > 0) try out.writeByte('|');
        try out.print("{s}@{d}", .{ text[run.start..run.end], run.level });
    }
    try std.testing.expectEqualStrings(expected, out.buffered());
}

test "ymui bidi: a left-to-right paragraph takes the fast path" {
    const gpa = std.testing.allocator;
    const paragraph = try gpa.create(Paragraph);
    defer gpa.destroy(paragraph);
    paragraph.* = .empty;
    for ([_][]const u8{ "hello world (1.5)", "नमस्ते 中文 👍🏽", "" }) |text| {
        try paragraph.resolve(text, .auto);
        try std.testing.expectEqual(0, paragraph.count);
        try std.testing.expectEqual(Direction.ltr, paragraph.base);
    }
    try std.testing.expect(is_ltr_only("a long ascii line that spans more than sixteen bytes"));
    try std.testing.expect(!is_ltr_only("a long ascii line that spans more than sixteen ש"));
    try std.testing.expect(!is_ltr_only("\u{2067}x"));
    try expect_visual("hello@0", "hello", .auto);
}

test "ymui bidi: Hebrew and Arabic paragraphs are right-to-left" {
    try expect_visual("שלום עולם@1", "שלום עולם", .auto);
    try expect_visual("مرحبا بالعالم@1", "مرحبا بالعالم", .auto);
    // Diacritics keep the level of their letter.
    try expect_visual("مَرْحَبًا@1", "مَرْحَبًا", .auto);
    try expect_visual("abc@2", "abc", .rtl);
}

test "ymui bidi: mixed runs go in visual order" {
    try expect_visual("abc @0|שלום@1| def@0", "abc שלום def", .auto);
    try expect_visual("abc @0|אבג דהו@1| def@0", "abc אבג דהו def", .auto);
    try expect_visual(" עולם@1|abc def@2|שלום @1", "שלום abc def עולם", .auto);
    try expect_visual(" שקל@1|1.5@2|מחיר @1", "מחיר 1.5 שקל", .auto);
    // A European digit after Arabic letters is an Arabic digit, a level above.
    try expect_visual("123@2|السعر @1", "السعر 123", .auto);
    // Emoji are neutral: they take the direction around them.
    try expect_visual("אב 👍 גד@1", "אב 👍 גד", .auto);
}

test "ymui bidi: brackets pair up and mirror on a right-to-left level" {
    const gpa = std.testing.allocator;
    const paragraph = try gpa.create(Paragraph);
    defer gpa.destroy(paragraph);
    paragraph.* = .empty;
    const rtl_text = "אבג (דהו)";
    try paragraph.resolve(rtl_text, .auto);
    const open = std.mem.findScalar(u8, rtl_text, '(').?;
    const close = std.mem.findScalar(u8, rtl_text, ')').?;
    try std.testing.expectEqual(1, paragraph.level_at(@intCast(open)));
    try std.testing.expectEqual(1, paragraph.level_at(@intCast(close)));
    try std.testing.expectEqual(')', display_codepoint('(', paragraph.level_at(@intCast(open))));
    try std.testing.expectEqual('[', display_codepoint(']', 1));
    try std.testing.expectEqual('}', display_codepoint('{', 3));
    try std.testing.expectEqual('<', display_codepoint('>', 1));
    try std.testing.expectEqual('(', display_codepoint('(', 0));
    // In a left-to-right paragraph, brackets around a Hebrew word keep the outer direction.
    try expect_visual("abc (@0|אבג@1|) def@0", "abc (אבג) def", .auto);
}

test "ymui bidi: isolates and marks set the direction" {
    const gpa = std.testing.allocator;
    const paragraph = try gpa.create(Paragraph);
    defer gpa.destroy(paragraph);
    paragraph.* = .empty;
    const text = "abc \u{2067}אבג\u{2069} def";
    try paragraph.resolve(text, .auto);
    try std.testing.expectEqual(Direction.ltr, paragraph.base);
    try std.testing.expectEqual(0, paragraph.level_at(4));
    try std.testing.expectEqual(1, paragraph.level_at(7));
    try std.testing.expectEqual(0, paragraph.level_at(@intCast(text.len - 1)));
    // A first strong letter inside an isolate does not set the paragraph direction.
    try paragraph.resolve("\u{2067}אבג\u{2069} abc", .auto);
    try std.testing.expectEqual(Direction.ltr, paragraph.base);
    try expect_visual("abc@2|\u{200f}@1", "\u{200f}abc", .auto);
    try expect_visual("abc@0", "abc", .ltr);
}

test "ymui bidi: a paragraph past the limit is an error" {
    const gpa = std.testing.allocator;
    const paragraph = try gpa.create(Paragraph);
    defer gpa.destroy(paragraph);
    paragraph.* = .empty;
    const text = try gpa.alloc(u8, (CODEPOINTS_MAX + 1) * 2);
    defer gpa.free(text);
    for (0..CODEPOINTS_MAX + 1) |index| @memcpy(text[index * 2 ..][0..2], "א");
    try std.testing.expectError(error.TooLong, paragraph.resolve(text, .auto));
}
test "ymui bidi: X10 sos uses explicit levels before I1/I2 resolution" {
    const gpa = std.testing.allocator;
    const paragraph = try gpa.create(Paragraph);
    defer gpa.destroy(paragraph);
    paragraph.* = .empty;
    const text = "a א1\u{202b}!a\u{202c}";
    try paragraph.resolve(text, .auto);
    const bang = std.mem.findScalar(u8, text, '!').?;
    try std.testing.expectEqual(@as(u8, 1), paragraph.level_at(@intCast(bang)));
}
