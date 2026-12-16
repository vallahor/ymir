//! Unicode display width (UAX #11 + Emoji Presentation) and grapheme cluster segmentation
//! (UAX #29) for terminal cells and the VT screen model.

const std = @import("std");
const assert = std.debug.assert;

pub const Measure = struct {
    len: usize,
    width: u2,
};

const Range = struct {
    lo: u21,
    hi: u21,
};

fn in_ranges(cp: u21, comptime ranges: []const Range) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// Zero-width combining marks, format characters, variation selectors, and tag characters.
const ZERO_WIDTH_RANGES = [_]Range{
    .{ .lo = 0x00AD, .hi = 0x00AD }, // SOFT HYPHEN
    .{ .lo = 0x0300, .hi = 0x036F }, // Combining Diacritical Marks
    .{ .lo = 0x0483, .hi = 0x0489 }, // Cyrillic combining
    .{ .lo = 0x0591, .hi = 0x05BD }, // Hebrew combining
    .{ .lo = 0x05BF, .hi = 0x05BF },
    .{ .lo = 0x05C1, .hi = 0x05C2 },
    .{ .lo = 0x05C4, .hi = 0x05C5 },
    .{ .lo = 0x05C7, .hi = 0x05C7 },
    .{ .lo = 0x0610, .hi = 0x061A }, // Arabic combining
    .{ .lo = 0x061C, .hi = 0x061C },
    .{ .lo = 0x064B, .hi = 0x065F },
    .{ .lo = 0x0670, .hi = 0x0670 },
    .{ .lo = 0x06D6, .hi = 0x06DC },
    .{ .lo = 0x06DF, .hi = 0x06E4 },
    .{ .lo = 0x06E7, .hi = 0x06E8 },
    .{ .lo = 0x06EA, .hi = 0x06ED },
    .{ .lo = 0x0711, .hi = 0x0711 },
    .{ .lo = 0x0730, .hi = 0x074A },
    .{ .lo = 0x07A6, .hi = 0x07B0 },
    .{ .lo = 0x07EB, .hi = 0x07F3 },
    .{ .lo = 0x07FD, .hi = 0x07FD },
    .{ .lo = 0x0816, .hi = 0x0819 },
    .{ .lo = 0x081B, .hi = 0x0823 },
    .{ .lo = 0x0825, .hi = 0x0827 },
    .{ .lo = 0x0829, .hi = 0x082D },
    .{ .lo = 0x0859, .hi = 0x085B },
    .{ .lo = 0x0898, .hi = 0x089F },
    .{ .lo = 0x08CA, .hi = 0x08E1 },
    .{ .lo = 0x08E3, .hi = 0x0902 },
    .{ .lo = 0x093A, .hi = 0x093A },
    .{ .lo = 0x093C, .hi = 0x093C },
    .{ .lo = 0x0941, .hi = 0x0948 },
    .{ .lo = 0x094D, .hi = 0x094D },
    .{ .lo = 0x0951, .hi = 0x0957 },
    .{ .lo = 0x0962, .hi = 0x0963 },
    .{ .lo = 0x0981, .hi = 0x0981 },
    .{ .lo = 0x09BC, .hi = 0x09BC },
    .{ .lo = 0x09C1, .hi = 0x09C4 },
    .{ .lo = 0x09CD, .hi = 0x09CD },
    .{ .lo = 0x09E2, .hi = 0x09E3 },
    .{ .lo = 0x09FE, .hi = 0x09FE },
    .{ .lo = 0x0E31, .hi = 0x0E31 }, // Thai combining
    .{ .lo = 0x0E34, .hi = 0x0E3A },
    .{ .lo = 0x0E47, .hi = 0x0E4E },
    .{ .lo = 0x1160, .hi = 0x11FF }, // Hangul Jungseong & Jongseong
    .{ .lo = 0x1AB0, .hi = 0x1AFF }, // Combining Diacritical Marks Extended
    .{ .lo = 0x1DC0, .hi = 0x1DFF }, // Combining Diacritical Marks Supplement
    .{ .lo = 0x200B, .hi = 0x200F }, // ZWSP, ZWNJ, ZWJ, LRM, RLM
    .{ .lo = 0x202A, .hi = 0x202E }, // Bidi overrides
    .{ .lo = 0x2060, .hi = 0x206F }, // Word Joiner, invisible operators
    .{ .lo = 0x20D0, .hi = 0x20FF }, // Combining Diacritical Marks for Symbols
    .{ .lo = 0xFE00, .hi = 0xFE0F }, // Variation Selectors 1..16
    .{ .lo = 0xFE20, .hi = 0xFE2F }, // Combining Half Marks
    .{ .lo = 0xFEFF, .hi = 0xFEFF }, // BOM / ZWNBSP
    .{ .lo = 0xE0001, .hi = 0xE007F }, // Tags
    .{ .lo = 0xE0100, .hi = 0xE01EF }, // Variation Selectors Supplement
};

/// East Asian Wide/Fullwidth + Emoji_Presentation=Yes + Regional Indicators.
const WIDE_RANGES = [_]Range{
    .{ .lo = 0x1100, .hi = 0x115F }, // Hangul Jamo Lead
    .{ .lo = 0x231A, .hi = 0x231B }, // Watch, Hourglass
    .{ .lo = 0x2329, .hi = 0x232A }, // Angle brackets
    .{ .lo = 0x23E9, .hi = 0x23EC }, // Media arrows
    .{ .lo = 0x23F0, .hi = 0x23F0 }, // Alarm clock
    .{ .lo = 0x23F3, .hi = 0x23F3 }, // Hourglass flowing
    .{ .lo = 0x25FD, .hi = 0x25FE }, // Medium small squares
    .{ .lo = 0x2614, .hi = 0x2615 }, // Umbrella, Hot beverage
    .{ .lo = 0x2648, .hi = 0x2653 }, // Zodiac
    .{ .lo = 0x267F, .hi = 0x267F }, // Wheelchair
    .{ .lo = 0x2693, .hi = 0x2693 }, // Anchor
    .{ .lo = 0x26A1, .hi = 0x26A1 }, // High voltage
    .{ .lo = 0x26AA, .hi = 0x26AB }, // White/black circle
    .{ .lo = 0x26BD, .hi = 0x26BE }, // Soccer, baseball
    .{ .lo = 0x26C4, .hi = 0x26C5 }, // Snowman, sun behind cloud
    .{ .lo = 0x26CE, .hi = 0x26CE }, // Ophiuchus
    .{ .lo = 0x26D4, .hi = 0x26D4 }, // No entry
    .{ .lo = 0x26EA, .hi = 0x26EA }, // Church
    .{ .lo = 0x26F2, .hi = 0x26F3 }, // Fountain, golf
    .{ .lo = 0x26F5, .hi = 0x26F5 }, // Sailboat
    .{ .lo = 0x26FA, .hi = 0x26FA }, // Tent
    .{ .lo = 0x26FD, .hi = 0x26FD }, // Fuel pump
    .{ .lo = 0x2705, .hi = 0x2705 }, // Check mark button
    .{ .lo = 0x270A, .hi = 0x270B }, // Raised fist/hand
    .{ .lo = 0x2728, .hi = 0x2728 }, // Sparkles
    .{ .lo = 0x274C, .hi = 0x274C }, // Cross mark
    .{ .lo = 0x274E, .hi = 0x274E }, // Cross mark button
    .{ .lo = 0x2753, .hi = 0x2755 }, // Question/exclamation
    .{ .lo = 0x2757, .hi = 0x2757 }, // Exclamation mark
    .{ .lo = 0x2795, .hi = 0x2797 }, // Plus/minus/divide
    .{ .lo = 0x27B0, .hi = 0x27B0 }, // Curly loop
    .{ .lo = 0x27BF, .hi = 0x27BF }, // Double curly loop
    .{ .lo = 0x2B1B, .hi = 0x2B1C }, // Black/white large square
    .{ .lo = 0x2B50, .hi = 0x2B50 }, // Star
    .{ .lo = 0x2B55, .hi = 0x2B55 }, // Hollow red circle
    .{ .lo = 0x2E80, .hi = 0x303E }, // CJK Radicals..Ideographic Symbols
    .{ .lo = 0x3041, .hi = 0x33FF }, // Hiragana, Katakana, Bopomofo, CJK Compat
    .{ .lo = 0x3400, .hi = 0x4DBF }, // CJK Extension A
    .{ .lo = 0x4E00, .hi = 0xA4CF }, // CJK Unified Ideographs, Yi
    .{ .lo = 0xA960, .hi = 0xA97C }, // Hangul Jamo Extended-A
    .{ .lo = 0xAC00, .hi = 0xD7A3 }, // Hangul Syllables
    .{ .lo = 0xF900, .hi = 0xFAFF }, // CJK Compatibility Ideographs
    .{ .lo = 0xFE10, .hi = 0xFE19 }, // Vertical Forms
    .{ .lo = 0xFE30, .hi = 0xFE6B }, // CJK Compatibility Forms / Small Form Variants
    .{ .lo = 0xFF01, .hi = 0xFF60 }, // Fullwidth ASCII variants
    .{ .lo = 0xFFE0, .hi = 0xFFE6 }, // Fullwidth symbols
    .{ .lo = 0x16FE0, .hi = 0x16FE4 }, // Ideographic Symbols and Punctuation
    .{ .lo = 0x17000, .hi = 0x187F7 }, // Tangut
    .{ .lo = 0x18800, .hi = 0x18CD5 }, // Tangut Components
    .{ .lo = 0x1B000, .hi = 0x1B122 }, // Kana Supplement
    .{ .lo = 0x1F004, .hi = 0x1F004 }, // Mahjong
    .{ .lo = 0x1F0CF, .hi = 0x1F0CF }, // Joker
    .{ .lo = 0x1F18E, .hi = 0x1F18E }, // AB button
    .{ .lo = 0x1F191, .hi = 0x1F19A }, // Squared CL..VS
    .{ .lo = 0x1F1E6, .hi = 0x1F1FF }, // Regional Indicator Symbols
    .{ .lo = 0x1F200, .hi = 0x1F2FF }, // Enclosed Ideographic Supplement
    .{ .lo = 0x1F300, .hi = 0x1F64F }, // Misc Symbols & Pictographs, Emoticons
    .{ .lo = 0x1F680, .hi = 0x1F6FF }, // Transport & Map Symbols
    .{ .lo = 0x1F7E0, .hi = 0x1F7EB }, // Geometric Shapes Extended (colored circles/squares)
    .{ .lo = 0x1F7F0, .hi = 0x1F7F0 }, // Heavy equals
    .{ .lo = 0x1F900, .hi = 0x1F9FF }, // Supplemental Symbols & Pictographs
    .{ .lo = 0x1FA70, .hi = 0x1FAFF }, // Symbols & Pictographs Extended-A
    .{ .lo = 0x20000, .hi = 0x2FFFD }, // CJK Extensions B..F
    .{ .lo = 0x30000, .hi = 0x3FFFD }, // CJK Extension G+
};

/// Codepoints that take emoji presentation (width 2) when followed by VS16 (U+FE0F).
const VS16_EMOJI_RANGES = [_]Range{
    .{ .lo = 0x0023, .hi = 0x0023 }, // #
    .{ .lo = 0x002A, .hi = 0x002A }, // *
    .{ .lo = 0x0030, .hi = 0x0039 }, // 0..9
    .{ .lo = 0x00A9, .hi = 0x00A9 }, // ©
    .{ .lo = 0x00AE, .hi = 0x00AE }, // ®
    .{ .lo = 0x203C, .hi = 0x203C }, // ‼
    .{ .lo = 0x2049, .hi = 0x2049 }, // ⁉
    .{ .lo = 0x2122, .hi = 0x2122 }, // ™
    .{ .lo = 0x2139, .hi = 0x2139 }, // ℹ
    .{ .lo = 0x2194, .hi = 0x2199 }, // Arrows
    .{ .lo = 0x21A9, .hi = 0x21AA }, // Curved arrows
    .{ .lo = 0x2328, .hi = 0x2328 }, // Keyboard
    .{ .lo = 0x23CF, .hi = 0x23CF }, // Eject
    .{ .lo = 0x23ED, .hi = 0x23EF }, // Media controls
    .{ .lo = 0x23F1, .hi = 0x23F2 }, // Stopwatch, timer
    .{ .lo = 0x23F8, .hi = 0x23FA }, // Pause/stop/record
    .{ .lo = 0x24C2, .hi = 0x24C2 }, // Circled M
    .{ .lo = 0x25AA, .hi = 0x25AB }, // Small squares
    .{ .lo = 0x25B6, .hi = 0x25B6 }, // Play
    .{ .lo = 0x25C0, .hi = 0x25C0 }, // Reverse
    .{ .lo = 0x25FB, .hi = 0x25FC }, // Medium squares
    .{ .lo = 0x2600, .hi = 0x26FF }, // Misc Symbols
    .{ .lo = 0x2700, .hi = 0x27BF }, // Dingbats (includes U+2764 heavy black heart)
    .{ .lo = 0x2934, .hi = 0x2935 }, // Curved arrows
    .{ .lo = 0x2B05, .hi = 0x2B07 }, // Directional arrows
    .{ .lo = 0x3030, .hi = 0x3030 }, // Wavy dash
    .{ .lo = 0x303D, .hi = 0x303D }, // Part alternation mark
    .{ .lo = 0x3297, .hi = 0x3297 }, // Congratulation
    .{ .lo = 0x3299, .hi = 0x3299 }, // Secret
    .{ .lo = 0x1F000, .hi = 0x1FAFF }, // SMP Emoji blocks
};

/// Extended_Pictographic ranges for UAX #29 GB11 (Emoji ZWJ sequences).
const EXTENDED_PICTOGRAPHIC_RANGES = [_]Range{
    .{ .lo = 0x00A9, .hi = 0x00A9 },
    .{ .lo = 0x00AE, .hi = 0x00AE },
    .{ .lo = 0x203C, .hi = 0x203C },
    .{ .lo = 0x2049, .hi = 0x2049 },
    .{ .lo = 0x2122, .hi = 0x2122 },
    .{ .lo = 0x2139, .hi = 0x2139 },
    .{ .lo = 0x2194, .hi = 0x2199 },
    .{ .lo = 0x21A9, .hi = 0x21AA },
    .{ .lo = 0x231A, .hi = 0x231B },
    .{ .lo = 0x2328, .hi = 0x2328 },
    .{ .lo = 0x23CF, .hi = 0x23CF },
    .{ .lo = 0x23E9, .hi = 0x23F3 },
    .{ .lo = 0x23F8, .hi = 0x23FA },
    .{ .lo = 0x24C2, .hi = 0x24C2 },
    .{ .lo = 0x25AA, .hi = 0x25AB },
    .{ .lo = 0x25B6, .hi = 0x25B6 },
    .{ .lo = 0x25C0, .hi = 0x25C0 },
    .{ .lo = 0x25FB, .hi = 0x25FE },
    .{ .lo = 0x2600, .hi = 0x27BF },
    .{ .lo = 0x2934, .hi = 0x2935 },
    .{ .lo = 0x2B05, .hi = 0x2B07 },
    .{ .lo = 0x2B1B, .hi = 0x2B1C },
    .{ .lo = 0x2B50, .hi = 0x2B50 },
    .{ .lo = 0x2B55, .hi = 0x2B55 },
    .{ .lo = 0x3030, .hi = 0x3030 },
    .{ .lo = 0x303D, .hi = 0x303D },
    .{ .lo = 0x3297, .hi = 0x3297 },
    .{ .lo = 0x3299, .hi = 0x3299 },
    .{ .lo = 0x1F000, .hi = 0x1FAFF },
};

pub fn is_regional_indicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

pub fn is_skin_tone_modifier(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

pub fn is_tag_spec(cp: u21) bool {
    return cp >= 0xE0020 and cp <= 0xE007F;
}

pub fn is_extended_pictographic(cp: u21) bool {
    return in_ranges(cp, &EXTENDED_PICTOGRAPHIC_RANGES);
}

pub fn is_extend(cp: u21) bool {
    if (cp == 0x200D) return false; // ZWJ is its own UAX #29 class
    if (is_skin_tone_modifier(cp)) return true; // Fitzpatrick modifiers are Extend in UAX #29
    return in_ranges(cp, &ZERO_WIDTH_RANGES);
}

fn is_control(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7F and cp <= 0x9F);
}

fn is_keycap_base(cp: u21) bool {
    return (cp >= '0' and cp <= '9') or cp == '#' or cp == '*';
}

/// Terminal column width of a single Unicode scalar value (wcwidth semantics).
pub fn codepointWidth(cp: u21) u2 {
    if (cp >= 0x20 and cp < 0x7F) return 1;
    if (is_control(cp)) return 0;
    if (in_ranges(cp, &ZERO_WIDTH_RANGES)) return 0;
    if (in_ranges(cp, &WIDE_RANGES)) return 2;
    return 1;
}

/// Returns true if `next` continues the grapheme cluster started by `prev` under UAX #29.
/// `state` tracks Extended_Pictographic + ZWJ and Regional Indicator pairing across the cluster.
pub const ClusterState = struct {
    in_emoji_zwj: bool = false,
    saw_zwj_after_emoji: bool = false,
    ri_odd: bool = false,
    in_tag_seq: bool = false,

    pub fn start(first: u21) ClusterState {
        return .{
            .in_emoji_zwj = is_extended_pictographic(first),
            .ri_odd = is_regional_indicator(first),
            .in_tag_seq = first == 0x1F3F4,
        };
    }

    pub fn should_join(self: *ClusterState, prev: u21, next: u21) bool {
        // GB3: CR x LF
        if (prev == '\r' and next == '\n') return true;
        // GB4 / GB5: break around controls (except handled above)
        if (is_control(prev) or is_control(next)) return false;

        // GB9: x (Extend | ZWJ)
        if (next == 0x200D) {
            if (self.in_emoji_zwj) self.saw_zwj_after_emoji = true;
            self.ri_odd = false;
            return true;
        }
        if (is_extend(next)) {
            if (is_tag_spec(next) and self.in_tag_seq) {
                if (next == 0xE007F) self.in_tag_seq = false;
            }
            self.saw_zwj_after_emoji = false;
            self.ri_odd = false;
            return true;
        }

        // GB11: Extended_Pictographic Extend* ZWJ x Extended_Pictographic
        if (self.saw_zwj_after_emoji and is_extended_pictographic(next)) {
            self.saw_zwj_after_emoji = false;
            self.in_emoji_zwj = true;
            self.ri_odd = false;
            return true;
        }

        // GB12 / GB13: Regional Indicator pairs
        if (self.ri_odd and is_regional_indicator(next)) {
            self.ri_odd = false;
            return true;
        }

        return false;
    }
};

/// Measures the first grapheme cluster in `cps` (codepoint count and terminal column width).
pub fn graphemeWidth(comptime T: type, cps: []const T) Measure {
    assert(cps.len > 0);
    const first: u21 = @intCast(cps[0]);
    if (is_control(first)) return .{ .len = 1, .width = 0 };

    var state = ClusterState.start(first);
    var len: usize = 1;
    var prev: u21 = first;
    var has_vs16 = false;
    var has_vs15 = false;
    var has_keycap = false;
    var has_zwj_emoji = false;

    while (len < cps.len) {
        const next: u21 = @intCast(cps[len]);
        const was_zwj = state.saw_zwj_after_emoji;
        if (!state.should_join(prev, next)) break;
        if (next == 0xFE0F) has_vs16 = true;
        if (next == 0xFE0E) has_vs15 = true;
        if (next == 0x20E3) has_keycap = true;
        if (was_zwj and is_extended_pictographic(next)) has_zwj_emoji = true;
        prev = next;
        len += 1;
    }

    var width = codepointWidth(first);
    if (has_keycap and is_keycap_base(first)) {
        width = 2;
    } else if (has_vs16 and !has_vs15 and width == 1 and in_ranges(first, &VS16_EMOJI_RANGES)) {
        width = 2;
    } else if (has_vs15 and width == 2 and
        !in_ranges(first, &[_]Range{.{ .lo = 0x2E80, .hi = 0xD7A3 }}))
    {
        width = 1;
        width = 2;
    }
    return .{ .len = len, .width = width };
}

test "unicode: ASCII, wide, combining, emoji ZWJ, VS16, flags, keycap, tags" {
    try std.testing.expectEqual(@as(u2, 1), codepointWidth('a'));
    try std.testing.expectEqual(@as(u2, 2), codepointWidth(0x65E5)); // 日
    try std.testing.expectEqual(@as(u2, 0), codepointWidth(0x0301));
    try std.testing.expectEqual(@as(u2, 1), codepointWidth(0x2764));
    try std.testing.expectEqual(@as(u2, 2), codepointWidth(0x1F1EF));

    const heart = [_]u21{ 0x2764, 0xFE0F };
    try std.testing.expectEqual(Measure{ .len = 2, .width = 2 }, graphemeWidth(u21, &heart));

    const flags = [_]u21{ 0x1F1EF, 0x1F1F5, 0x1F1FA, 0x1F1F8 };
    try std.testing.expectEqual(Measure{ .len = 2, .width = 2 }, graphemeWidth(u21, &flags));

    const kiss = [_]u21{
        0x1F468, 0x1F3FB, 0x200D, 0x2764,  0xFE0F,
        0x200D,  0x1F48B, 0x200D, 0x1F468, 0x1F3FC,
    };
    try std.testing.expectEqual(Measure{ .len = kiss.len, .width = 2 }, graphemeWidth(u21, &kiss));

    const england = [_]u21{ 0x1F3F4, 0xE0067, 0xE0062, 0xE0065, 0xE006E, 0xE0067, 0xE007F };
    const eng_got = graphemeWidth(u21, &england);
    try std.testing.expectEqual(Measure{ .len = england.len, .width = 2 }, eng_got);
    const keycap = [_]u21{ '1', 0xFE0F, 0x20E3 };
    try std.testing.expectEqual(Measure{ .len = 3, .width = 2 }, graphemeWidth(u21, &keycap));
}
