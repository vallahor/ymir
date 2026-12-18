//! Line break opportunities after the Unicode line breaking algorithm (UAX #14), as a small
//! state machine that reads one codepoint at a time and keeps no buffer: `State.step` tells
//! whether a break may come before the codepoint, and returns the state after it. The caller
//! commits the new state only when it takes the codepoint, so a peek costs nothing.
//!
//! The classes are a closed enum; `class_of` resolves the classes that rule LB1 maps to others
//! (AI, SA, XX to AL; CJ to NS), so the pair rules see only the classes they name. The table
//! covers the scripts the interface shows: Latin, Greek, Cyrillic, Arabic, Hebrew, Devanagari,
//! CJK (ideographs, kana, Hangul), emoji and the general punctuation blocks.
//!
//! Two choices of this implementation: an emoji modifier (EM) never starts a break, whatever
//! comes before it, so a skin tone stays with its emoji; and rule LB30 does not test the East
//! Asian width of the parenthesis.

const std = @import("std");

const assert = std.debug.assert;

/// A line break class. The order has no meaning.
pub const Class = enum(u8) {
    /// Mandatory break after: form feed, line and paragraph separators.
    bk,
    cr,
    lf,
    /// Next line (U+0085).
    nl,
    sp,
    /// Zero width space.
    zw,
    /// Word joiner and zero width no-break space: never a break on either side.
    wj,
    /// Glue: no-break space and the non-breaking hyphen.
    gl,
    /// A combining mark: takes the class of its base.
    cm,
    zwj,
    /// Opening punctuation.
    op,
    /// Closing punctuation.
    cl,
    /// Closing parenthesis.
    cp,
    /// Quotation mark.
    qu,
    /// Exclamation and interrogation.
    ex,
    /// Nonstarter: small kana, iteration marks.
    ns,
    /// Infix numeric separator: comma, full stop, colon.
    is,
    /// Symbol that allows a break after it: the slash.
    sy,
    hy,
    /// Break after: the soft hyphen, the dashes, the ideographic space.
    ba,
    /// Break before.
    bb,
    /// Break on either side but not between two (em dash).
    b2,
    nu,
    /// Prefix numeric: currency signs.
    pr,
    /// Postfix numeric: percent, degree.
    po,
    /// Alphabetic and the classes LB1 maps to it.
    al,
    /// Hebrew letter.
    hl,
    /// Ideographic: CJK ideographs, kana, most emoji.
    id,
    /// Emoji base that takes a skin tone.
    eb,
    /// Emoji modifier (skin tone).
    em,
    /// Regional indicator.
    ri,
    /// Inseparable: the leaders and the ellipsis.
    in,
    /// Hangul leading, vowel and trailing jamo and the two syllable kinds.
    jl,
    jv,
    jt,
    h2,
    h3,
};

/// The kind of a break before a codepoint.
pub const Break = enum(u2) {
    prohibited,
    allowed,
    mandatory,

    pub fn is_break(action: Break) bool {
        return switch (action) {
            .prohibited => false,
            .allowed, .mandatory => true,
        };
    }
};

pub const Step = struct {
    action: Break,
    state: State,
};

/// The context the pair rules read. A value of a few bytes: the caller copies it to peek.
pub const State = struct {
    /// The class of the last codepoint that is not a space, after LB9 and LB10; null at the
    /// start of the text.
    previous: ?Class = null,
    /// Spaces came after `previous`.
    spaces: bool = false,
    /// The last codepoint was U+200D (LB8a).
    previous_zwj: bool = false,
    /// The run of regional indicators that ends at `previous` has an odd length (LB30a).
    ri_odd: bool = false,
    /// `previous` is a hyphen after a Hebrew letter (LB21a).
    hebrew_hyphen: bool = false,

    /// The break before `codepoint` and the state after it.
    pub fn step(state: State, codepoint: u21) Step {
        return state.step_class(class_of(codepoint));
    }

    pub fn step_class(state: State, raw: Class) Step {
        var next = state;
        const before = state.previous orelse {
            // LB2: no break at the start of the text. LB10: a leading mark is alphabetic.
            next = .{ .previous = mark_base(raw), .previous_zwj = raw == .zwj };
            if (raw == .sp) next = .{ .previous = .sp, .spaces = true };
            if (raw == .ri) next.ri_odd = true;
            return .{ .action = .prohibited, .state = next };
        };
        // LB4, LB5: a break after a hard line end; CR LF stays together.
        if (!state.spaces) switch (before) {
            .bk, .lf, .nl => return .{ .action = .mandatory, .state = fresh(raw) },
            .cr => if (raw != .lf) return .{ .action = .mandatory, .state = fresh(raw) },
            else => {},
        };
        switch (raw) {
            // LB6: no break before a hard line end.
            .bk, .cr, .lf, .nl => return .{ .action = .prohibited, .state = fresh(raw) },
            // LB7: no break before a space or a zero width space.
            .sp => {
                next.spaces = true;
                next.previous_zwj = false;
                next.hebrew_hyphen = false;
                return .{ .action = .prohibited, .state = next };
            },
            .zw => return .{ .action = .prohibited, .state = fresh(raw) },
            else => {},
        }
        // LB8: a break after a zero width space and the spaces after it.
        if (before == .zw) return .{ .action = .allowed, .state = fresh(raw) };
        // LB8a: no break after a zero width joiner.
        const joined = state.previous_zwj and !state.spaces;
        // LB9: a mark joins its base and takes its class.
        if ((raw == .cm or raw == .zwj) and !state.spaces) {
            next.previous_zwj = raw == .zwj;
            return .{ .action = .prohibited, .state = next };
        }
        const current = mark_base(raw);
        next = .{
            .previous = current,
            .previous_zwj = raw == .zwj,
            .ri_odd = current == .ri and !(before == .ri and !state.spaces and state.ri_odd),
            .hebrew_hyphen = (current == .hy or current == .ba) and before == .hl and
                !state.spaces,
        };
        const action: Break = if (joined) .prohibited else state.pair(before, current);
        return .{ .action = action, .state = next };
    }

    /// The pair rules LB11 to LB31 between `before` (with `state.spaces` between) and `current`.
    fn pair(state: State, before: Class, current: Class) Break {
        const spaces = state.spaces;
        // LB11: never a break next to a word joiner.
        if (current == .wj) return .prohibited;
        if (before == .wj and !spaces) return .prohibited;
        // LB12: no break after glue. LB12a: no break before glue, but after a space or a dash.
        if (before == .gl and !spaces) return .prohibited;
        if (current == .gl and !spaces and before != .ba and before != .hy) return .prohibited;
        // LB13: no break before closing punctuation, even after spaces.
        switch (current) {
            .cl, .cp, .ex, .is, .sy => return .prohibited,
            else => {},
        }
        // LB14: no break after opening punctuation and the spaces after it.
        if (before == .op) return .prohibited;
        // LB15, LB16, LB17.
        if (before == .qu and current == .op) return .prohibited;
        if ((before == .cl or before == .cp) and current == .ns) return .prohibited;
        if (before == .b2 and current == .b2) return .prohibited;
        // LB18: a break after spaces.
        if (spaces) return .allowed;
        // A tailoring: a skin tone stays with whatever comes before it.
        if (current == .em) return .prohibited;
        // LB19: no break next to a quotation mark.
        if (current == .qu or before == .qu) return .prohibited;
        // LB21: no break before a hyphen, a break-after mark or a nonstarter; after break-before.
        switch (current) {
            .ba, .hy, .ns => return .prohibited,
            else => {},
        }
        if (before == .bb) return .prohibited;
        // LB21a: a Hebrew letter, a hyphen, then no break.
        if (state.hebrew_hyphen) return .prohibited;
        // LB21b: no break between a solidus and a Hebrew letter.
        if (before == .sy and current == .hl) return .prohibited;
        // LB22: no break before an inseparable.
        if (current == .in) return .prohibited;
        if (numeric_pair(before, current)) return .prohibited;
        if (hangul_pair(before, current)) return .prohibited;
        // LB28: no break between two letters. LB29: none after a numeric separator either.
        if (is_letter(before) and is_letter(current)) return .prohibited;
        if (before == .is and is_letter(current)) return .prohibited;
        // LB30: no break between a letter or a digit and a parenthesis.
        if ((is_letter(before) or before == .nu) and current == .op) return .prohibited;
        if (before == .cp and (is_letter(current) or current == .nu)) return .prohibited;
        // LB30a: regional indicators pair up.
        if (before == .ri and current == .ri and state.ri_odd) return .prohibited;
        // LB30b, then LB31: a break everywhere else.
        return .allowed;
    }
};

fn fresh(class: Class) State {
    var state: State = .{ .previous = mark_base(class), .previous_zwj = class == .zwj };
    if (class == .ri) state.ri_odd = true;
    return state;
}

/// LB10: a mark or a joiner with no base is alphabetic.
fn mark_base(class: Class) Class {
    return switch (class) {
        .cm, .zwj => .al,
        else => class,
    };
}

fn is_letter(class: Class) bool {
    return class == .al or class == .hl;
}

/// LB23 to LB25: letters, digits and the signs of a number stay together.
fn numeric_pair(before: Class, current: Class) bool {
    if (is_letter(before) and current == .nu) return true;
    if (before == .nu and is_letter(current)) return true;
    const ideographic = current == .id or current == .eb or current == .em;
    if (before == .pr and ideographic) return true;
    if ((before == .id or before == .eb or before == .em) and current == .po) return true;
    if ((before == .pr or before == .po) and is_letter(current)) return true;
    if (is_letter(before) and (current == .pr or current == .po)) return true;
    return switch (before) {
        .cl, .cp => current == .po or current == .pr,
        .nu => switch (current) {
            .po, .pr, .nu => true,
            else => false,
        },
        .po, .pr => current == .op or current == .nu,
        .hy, .is, .sy => current == .nu,
        else => false,
    };
}

/// LB26, LB27: a Korean syllable block stays together, and with its numeric signs.
fn hangul_pair(before: Class, current: Class) bool {
    const korean_before = switch (before) {
        .jl, .jv, .jt, .h2, .h3 => true,
        else => false,
    };
    const korean_current = switch (current) {
        .jl, .jv, .jt, .h2, .h3 => true,
        else => false,
    };
    if (korean_before and current == .po) return true;
    if (before == .pr and korean_current) return true;
    return switch (before) {
        .jl => switch (current) {
            .jl, .jv, .h2, .h3 => true,
            else => false,
        },
        .jv, .h2 => current == .jv or current == .jt,
        .jt, .h3 => current == .jt,
        else => false,
    };
}

const ASCII_CLASSES: [128]Class = table: {
    var table: [128]Class = @splat(.al);
    for (0..0x20) |index| table[index] = .cm;
    table['\t'] = .ba;
    table['\n'] = .lf;
    table[0x0b] = .bk;
    table[0x0c] = .bk;
    table['\r'] = .cr;
    table[0x7f] = .cm;
    table[' '] = .sp;
    table['!'] = .ex;
    table['"'] = .qu;
    table['$'] = .pr;
    table['%'] = .po;
    table['\''] = .qu;
    table['('] = .op;
    table[')'] = .cp;
    table['+'] = .pr;
    table[','] = .is;
    table['-'] = .hy;
    table['.'] = .is;
    table['/'] = .sy;
    for ('0'..'9' + 1) |index| table[index] = .nu;
    table[':'] = .is;
    table[';'] = .is;
    table['?'] = .ex;
    table['['] = .op;
    table['\\'] = .pr;
    table[']'] = .cp;
    table['{'] = .op;
    table['|'] = .ba;
    table['}'] = .cl;
    break :table table;
};

/// The line break class of `codepoint`, with the LB1 mappings applied.
pub fn class_of(codepoint: u21) Class {
    if (codepoint < 0x80) return ASCII_CLASSES[codepoint];
    return switch (codepoint) {
        0x85 => .nl,
        0x80...0x84, 0x86...0x9f => .cm,
        0xa0 => .gl,
        0xa1, 0xbf => .op,
        0xa2, 0xb0 => .po,
        0xa3...0xa5, 0xb1 => .pr,
        0xab, 0xbb => .qu,
        0xad => .ba,
        0xb4 => .bb,
        0x02c8, 0x02cc, 0x02df => .bb,
        0x034f => .gl,
        0x0300...0x034e, 0x0350...0x036f, 0x0483...0x0489 => .cm,
        0x037e => .is,
        0x0589 => .is,
        0x058a => .ba,
        // Hebrew: points and accents, the maqaf, letters, punctuation.
        0x0591...0x05bd, 0x05bf, 0x05c1, 0x05c2, 0x05c4, 0x05c5, 0x05c7 => .cm,
        0x05be => .ba,
        0x05d0...0x05ea, 0x05ef...0x05f2 => .hl,
        0x05c0, 0x05c3, 0x05c6, 0x05f3, 0x05f4 => .al,
        // Arabic: signs, marks, digits and separators; the letters are alphabetic.
        0x0600...0x0605, 0x06dd, 0x08e2 => .al,
        0x0609...0x060b, 0x066a => .po,
        0x060c, 0x060d => .is,
        0x061b, 0x061d...0x061f, 0x06d4 => .ex,
        0x0610...0x061a, 0x061c, 0x064b...0x065f, 0x0670, 0x06d6...0x06dc => .cm,
        0x06df...0x06e4, 0x06e7, 0x06e8, 0x06ea...0x06ed => .cm,
        0x0660...0x0669, 0x066b, 0x066c, 0x06f0...0x06f9 => .nu,
        0x0711, 0x0730...0x074a, 0x07a6...0x07b0, 0x07eb...0x07f3 => .cm,
        0x0816...0x082d, 0x0859...0x085b, 0x0898...0x089f, 0x08ca...0x08e1 => .cm,
        0x08e3...0x08ff => .cm,
        // Devanagari: signs, viramas and vowel signs join the letter before them.
        0x0900...0x0903, 0x093a...0x093c, 0x093e...0x094f, 0x0951...0x0957 => .cm,
        0x0962, 0x0963 => .cm,
        0x0964, 0x0965 => .ba,
        0x0966...0x096f => .nu,
        // Other Indic scripts: their marks join; the letters are alphabetic.
        0x0981...0x0983, 0x09bc, 0x09be...0x09cd, 0x09d7, 0x09e2, 0x09e3 => .cm,
        0x09e6...0x09ef, 0x0a66...0x0a6f, 0x0ae6...0x0aef, 0x0b66...0x0b6f => .nu,
        0x0be6...0x0bef, 0x0c66...0x0c6f, 0x0ce6...0x0cef, 0x0d66...0x0d6f => .nu,
        0x0a01...0x0a03, 0x0a3c...0x0a51, 0x0a70, 0x0a71, 0x0a75 => .cm,
        0x0a81...0x0a83, 0x0abc, 0x0abe...0x0acd, 0x0ae2, 0x0ae3 => .cm,
        0x0b01...0x0b03, 0x0b3c, 0x0b3e...0x0b57, 0x0b62, 0x0b63 => .cm,
        0x0b82, 0x0bbe...0x0bcd, 0x0bd7 => .cm,
        0x0c00...0x0c04, 0x0c3c, 0x0c3e...0x0c56, 0x0c62, 0x0c63 => .cm,
        0x0c81...0x0c83, 0x0cbc, 0x0cbe...0x0cd6, 0x0ce2, 0x0ce3 => .cm,
        0x0d00...0x0d03, 0x0d3b, 0x0d3c, 0x0d3e...0x0d4d, 0x0d57, 0x0d62, 0x0d63 => .cm,
        0x0d81...0x0d83, 0x0dca...0x0ddf, 0x0df2, 0x0df3 => .cm,
        // Thai and Lao have no dictionary here: the runs stay whole between spaces.
        0x0e50...0x0e59, 0x0ed0...0x0ed9 => .nu,
        0x0f0b => .ba,
        0x1000...0x109f => .al,
        // Hangul jamo.
        0x1100...0x115f, 0xa960...0xa97c => .jl,
        0x1160...0x11a7, 0xd7b0...0xd7c6 => .jv,
        0x11a8...0x11ff, 0xd7cb...0xd7fb => .jt,
        0x1680 => .ba,
        0x17d4, 0x17d5, 0x17d8, 0x17da => .ba,
        0x180e => .gl,
        0x1ab0...0x1aff, 0x1dc0...0x1dff => .cm,
        // General punctuation.
        0x2000...0x2006, 0x2008...0x200a => .ba,
        0x2007, 0x2011, 0x202f => .gl,
        0x200b => .zw,
        0x200c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x206f => .cm,
        0x200d => .zwj,
        0x2010, 0x2012, 0x2013 => .ba,
        0x2014 => .b2,
        0x2015, 0x2016, 0x2017, 0x2020, 0x2021 => .al,
        0x2018, 0x2019, 0x201b...0x201d, 0x201f, 0x2039, 0x203a, 0x2e00...0x2e0d => .qu,
        0x201a, 0x201e, 0x2045, 0x207d, 0x208d => .op,
        0x2022, 0x2023, 0x2027 => .ba,
        0x2024...0x2026 => .in,
        0x2028, 0x2029 => .bk,
        0x2030...0x2037 => .po,
        0x203c, 0x203d, 0x2047...0x2049 => .ns,
        0x2044 => .is,
        0x2046, 0x207e, 0x208e => .cl,
        0x2060, 0xfeff => .wj,
        0x20a0...0x20a6, 0x20a8...0x20b5, 0x20b8...0x20ba, 0x20bc, 0x20bd, 0x20bf => .pr,
        0x20a7, 0x20b6, 0x20b7, 0x20bb, 0x20be, 0x20c0 => .po,
        0x2103, 0x2109, 0x2116 => .po,
        0x20d0...0x20ff => .cm,
        0x2212, 0x2213 => .pr,
        0x2308, 0x230a, 0x2329, 0x2768, 0x276a, 0x276c, 0x276e, 0x2770, 0x2772, 0x2774 => .op,
        0x2309, 0x230b, 0x232a, 0x2769, 0x276b, 0x276d, 0x276f, 0x2771, 0x2773, 0x2775 => .cl,
        0x275b...0x2760 => .qu,
        0x261d, 0x26f9, 0x270a...0x270d => .eb,
        0x231a, 0x231b, 0x23f0...0x23f3, 0x2600...0x261c, 0x261e...0x26f8 => .id,
        0x26fa...0x2709, 0x270e...0x275a, 0x2761...0x2767, 0x2794...0x27bf => .id,
        0x2e80...0x2fff => .id,
        // CJK symbols and punctuation, kana.
        0x3000 => .ba,
        0x3001, 0x3002, 0x3009, 0x300b, 0x300d, 0x300f, 0x3011, 0x3015, 0x3017 => .cl,
        0x3019, 0x301b, 0x301e, 0x301f => .cl,
        0x3008, 0x300a, 0x300c, 0x300e, 0x3010, 0x3014, 0x3016, 0x3018, 0x301a, 0x301d => .op,
        0x3005, 0x301c, 0x303b, 0x303c, 0x309b...0x309e, 0x30a0, 0x30fb, 0x30fd, 0x30fe => .ns,
        0x3041, 0x3043, 0x3045, 0x3047, 0x3049, 0x3063, 0x3083, 0x3085, 0x3087, 0x308e => .ns,
        0x3095, 0x3096, 0x30a1, 0x30a3, 0x30a5, 0x30a7, 0x30a9, 0x30c3, 0x30e3, 0x30e5 => .ns,
        0x30e7, 0x30ee, 0x30f5, 0x30f6, 0x30fc, 0x31f0...0x31ff => .ns,
        0x302a...0x302f, 0x3099, 0x309a => .cm,
        0x3003, 0x3004, 0x3006, 0x3007, 0x3012, 0x3013, 0x3020...0x3029, 0x3030...0x303a => .id,
        0x303d...0x3040, 0x3042, 0x3044, 0x3046, 0x3048, 0x304a...0x3062, 0x3064...0x3082 => .id,
        0x3084, 0x3086, 0x3088...0x308d, 0x308f...0x3094, 0x3097, 0x3098, 0x309f => .id,
        0x30a2, 0x30a4, 0x30a6, 0x30a8, 0x30aa...0x30c2, 0x30c4...0x30e2, 0x30e4, 0x30e6 => .id,
        0x30e8...0x30ed, 0x30ef...0x30f4, 0x30f7...0x30fa, 0x30ff...0x31ef => .id,
        0x3200...0x4dbf, 0x4e00...0x9fff, 0xa000...0xa48f, 0xf900...0xfaff => .id,
        0xa4d0...0xa4fd, 0xa8e0...0xa8f1 => .al,
        0xac00...0xd7a3 => if ((codepoint - 0xac00) % 28 == 0) .h2 else .h3,
        0xfe00...0xfe0f, 0xfe20...0xfe2f => .cm,
        0xfe10, 0xfe11, 0xfe12, 0xfe50, 0xfe52 => .cl,
        0xfe13, 0xfe14, 0xfe55 => .ns,
        0xfe15, 0xfe16, 0xfe56, 0xfe57 => .ex,
        0xfe17, 0xfe35, 0xfe37, 0xfe39, 0xfe3b, 0xfe3d, 0xfe3f, 0xfe41, 0xfe43, 0xfe47 => .op,
        0xfe59, 0xfe5b, 0xfe5d => .op,
        0xfe18, 0xfe36, 0xfe38, 0xfe3a, 0xfe3c, 0xfe3e, 0xfe40, 0xfe42, 0xfe44, 0xfe48 => .cl,
        0xfe5a, 0xfe5c, 0xfe5e => .cl,
        0xfe30...0xfe34, 0xfe45, 0xfe46, 0xfe49...0xfe4f, 0xfe51, 0xfe58, 0xfe5f...0xfe6b => .id,
        // Fullwidth forms.
        0xff01, 0xff1f => .ex,
        0xff08, 0xff3b, 0xff5b, 0xff5f, 0xff62 => .op,
        0xff09, 0xff0c, 0xff0e, 0xff3d, 0xff5d, 0xff60, 0xff61, 0xff63, 0xff64 => .cl,
        0xff1a, 0xff1b, 0xff65, 0xff67...0xff70, 0xff9e, 0xff9f => .ns,
        0xff02...0xff07, 0xff0a, 0xff0b, 0xff0d, 0xff0f...0xff19, 0xff1c...0xff1e => .id,
        0xff20...0xff3a, 0xff3c, 0xff3e...0xff5a, 0xff5c, 0xff5e => .id,
        0xffe0 => .po,
        0xffe1, 0xffe5, 0xffe6 => .pr,
        0xfffc => .cm,
        // Emoji: skin tones, the bases that take them, flags; other pictographs are ideographic.
        0x1f3fb...0x1f3ff => .em,
        0x1f1e6...0x1f1ff => .ri,
        0x1f385, 0x1f3c2...0x1f3c4, 0x1f3c7, 0x1f3ca...0x1f3cc, 0x1f442, 0x1f443 => .eb,
        0x1f446...0x1f450, 0x1f466...0x1f478, 0x1f47c, 0x1f481...0x1f483 => .eb,
        0x1f485...0x1f487, 0x1f48f, 0x1f491, 0x1f4aa, 0x1f574, 0x1f575, 0x1f57a => .eb,
        0x1f590, 0x1f595, 0x1f596, 0x1f645...0x1f647, 0x1f64b...0x1f64f, 0x1f6a3 => .eb,
        0x1f6b4...0x1f6b6, 0x1f6c0, 0x1f6cc, 0x1f90c, 0x1f90f, 0x1f918...0x1f91f => .eb,
        0x1f926, 0x1f930...0x1f939, 0x1f93c...0x1f93e, 0x1f977, 0x1f9b5, 0x1f9b6 => .eb,
        0x1f9b8, 0x1f9b9, 0x1f9bb, 0x1f9cd...0x1f9cf, 0x1f9d1...0x1f9dd, 0x1fac3...0x1fac5 => .eb,
        0x1faf0...0x1faf8 => .eb,
        0x1f000...0x1f1e5, 0x1f200...0x1f384, 0x1f386...0x1f3c1, 0x1f3c5, 0x1f3c6 => .id,
        0x1f3c8, 0x1f3c9, 0x1f3cd...0x1f3fa, 0x1f400...0x1f441, 0x1f444, 0x1f445 => .id,
        0x1f451...0x1f465, 0x1f479...0x1f47b, 0x1f47d...0x1f480, 0x1f484, 0x1f488...0x1f48e => .id,
        0x1f490, 0x1f492...0x1f4a9, 0x1f4ab...0x1f573, 0x1f576...0x1f579, 0x1f57b...0x1f58f => .id,
        0x1f591...0x1f594, 0x1f597...0x1f644, 0x1f648...0x1f64a, 0x1f650...0x1f6a2 => .id,
        0x1f6a4...0x1f6b3, 0x1f6b7...0x1f6bf, 0x1f6c1...0x1f6cb, 0x1f6cd...0x1f90b => .id,
        0x1f90d, 0x1f90e, 0x1f910...0x1f917, 0x1f920...0x1f925, 0x1f927...0x1f92f => .id,
        0x1f93a, 0x1f93b, 0x1f93f...0x1f976, 0x1f978...0x1f9b4, 0x1f9b7, 0x1f9ba => .id,
        0x1f9bc...0x1f9cc, 0x1f9d0, 0x1f9de...0x1fac2, 0x1fac6...0x1faef => .id,
        0x1faf9...0x1fffd, 0x20000...0x2fffd, 0x30000...0x3fffd => .id,
        0xe0001, 0xe0020...0xe007f, 0xe0100...0xe01ef => .cm,
        else => .al,
    };
}

/// The break opportunities of a text: each offset where a line may end, in order. The end of
/// the text is the last one.
pub const Iterator = struct {
    text: []const u8,
    position: u32 = 0,
    state: State = .{},

    pub fn init(text: []const u8) Iterator {
        assert(text.len <= std.math.maxInt(u32));
        return .{ .text = text };
    }

    pub const Opportunity = struct { offset: u32, action: Break };

    /// The next offset where a break may come, or null after the end. A loop over the text:
    /// each round reads one codepoint.
    pub fn next(iterator: *Iterator) ?Opportunity {
        const length: u32 = @intCast(iterator.text.len);
        if (iterator.position > length) return null;
        while (iterator.position < length) {
            const start = iterator.position;
            const end = codepoint_end(iterator.text, start);
            const codepoint = decode(iterator.text[start..end]);
            const result = iterator.state.step(codepoint);
            iterator.state = result.state;
            iterator.position = end;
            if (start > 0 and result.action.is_break()) {
                return .{ .offset = start, .action = result.action };
            }
        }
        iterator.position = length + 1;
        return .{ .offset = length, .action = .mandatory };
    }
};

/// The end of the UTF-8 sequence at `start`; a bad or cut sequence is one byte.
pub fn codepoint_end(text: []const u8, start: u32) u32 {
    assert(start < text.len);
    const length = std.unicode.utf8ByteSequenceLength(text[start]) catch 1;
    if (start + length > text.len) return start + 1;
    return start + length;
}

/// The codepoint of one UTF-8 sequence; a bad one is U+FFFD.
pub fn decode(bytes: []const u8) u21 {
    if (bytes.len == 1 and bytes[0] < 0x80) return bytes[0];
    return std.unicode.utf8Decode(bytes) catch std.unicode.replacement_character;
}

/// The offsets of the break opportunities inside `text` (not its end), joined by `|` in a
/// fixed buffer, for the tests.
fn expect_breaks(expected: []const u8, text: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var iterator: Iterator = .init(text);
    var start: u32 = 0;
    while (iterator.next()) |opportunity| {
        if (start > 0) try out.writeByte('|');
        try out.writeAll(text[start..opportunity.offset]);
        start = opportunity.offset;
        if (opportunity.offset == text.len) break;
    }
    try std.testing.expectEqualStrings(expected, out.buffered());
}

test "ymui uax14: spaces, hyphens and the solidus give breaks after them" {
    try expect_breaks("the |quick |fox", "the quick fox");
    try expect_breaks("well-|known", "well-known");
    try expect_breaks("a/|b", "a/b");
    // A hyphen before a digit is a minus sign.
    try expect_breaks("x |-5", "x -5");
    try expect_breaks("ab\u{ad}|cd", "ab\u{ad}cd");
}

test "ymui uax14: CJK ideographs break between them, never before closing marks" {
    try expect_breaks("中|文|字|符", "中文字符");
    try expect_breaks("中|文。", "中文。");
    try expect_breaks("「中|文」", "「中文」");
    // A small kana is a nonstarter: no break before it.
    try expect_breaks("ちょっ|と", "ちょっと");
    try expect_breaks("한|국|어 |문|장", "한국어 문장");
}

test "ymui uax14: no break before closing or after opening punctuation" {
    try expect_breaks("(abc) |def", "(abc) def");
    try expect_breaks("( abc )", "( abc )");
    try expect_breaks("wait! |go", "wait! go");
    try expect_breaks("a, |b; |c", "a, b; c");
    try expect_breaks("[x]", "[x]");
}

test "ymui uax14: glue and word joiners prohibit breaks" {
    try expect_breaks("10\u{a0}km", "10\u{a0}km");
    try expect_breaks("a\u{2060}b", "a\u{2060}b");
    try expect_breaks("a\u{feff}b", "a\u{feff}b");
    try expect_breaks("a\u{200b}|b", "a\u{200b}b");
    try expect_breaks("x\u{2011}y", "x\u{2011}y");
}

test "ymui uax14: numbers keep their prefix, postfix and separators" {
    try expect_breaks("$1,000.50", "$1,000.50");
    try expect_breaks("50% |off", "50% off");
    try expect_breaks("(12)", "(12)");
    try expect_breaks("٣٤٥٫٦", "٣٤٥٫٦");
}

test "ymui uax14: marks and emoji sequences stay with their base" {
    // Devanagari: virama conjuncts and vowel signs.
    try expect_breaks(
        "नमस्ते |" ++ "दुनिया",
        "नमस्ते " ++ "दुनिया",
    );
    try expect_breaks("क्षत्रिय", "क्षत्रिय");
    // Arabic and Hebrew diacritics.
    try expect_breaks("مَرْحَبًا |بِكُمْ", "مَرْحَبًا بِكُمْ");
    try expect_breaks("שָׁלוֹם |עוֹלָם", "שָׁלוֹם עוֹלָם");
    // A skin tone, a joined family, a flag pair and a keycap.
    try expect_breaks("👍🏽|👨‍👩‍👧", "👍🏽👨‍👩‍👧");
    try expect_breaks("🇯🇵|🇫🇷", "🇯🇵🇫🇷");
    try expect_breaks("1️⃣", "1️⃣");
    try expect_breaks("e\u{301}", "e\u{301}");
    try expect_breaks("❤️|🔥", "❤️🔥");
}

test "ymui uax14: hard line ends are mandatory breaks" {
    var iterator: Iterator = .init("a\r\nb\nc");
    const first = iterator.next().?;
    try std.testing.expectEqual(3, first.offset);
    try std.testing.expectEqual(Break.mandatory, first.action);
    const second = iterator.next().?;
    try std.testing.expectEqual(5, second.offset);
    try std.testing.expectEqual(Break.mandatory, second.action);
    try std.testing.expectEqual(6, iterator.next().?.offset);
    try std.testing.expectEqual(null, iterator.next());
}

test "ymui uax14: a peek does not change the state" {
    const state: State = .{};
    const after = state.step('(').state;
    const peek = after.step('a');
    try std.testing.expectEqual(Break.prohibited, peek.action);
    try std.testing.expectEqual(Class.op, after.previous.?);
    try std.testing.expectEqual(Class.al, peek.state.previous.?);
}
test "ymui uax14: leading space sets spaces flag for LB18 and following classes" {
    try expect_breaks(" |\"x\"", " \"x\"");
    try expect_breaks(" |-5", " -5");
    try expect_breaks(" |\u{00a0}km", " \u{00a0}km");
    try expect_breaks(" |\u{0301}a", " \u{0301}a");
}
