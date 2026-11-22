//! The GUI's text: the bundled fonts, the font of each text role, the glyphs of a text and the
//! atlas. stb_truetype reads the fonts and draws the glyphs at the physical pixel size. The
//! atlas keeps the drawn glyphs and the corner masks of the shapes in one coverage bitmap of a
//! fixed size, filled when a glyph or a mask is first asked for; the window uploads what changed
//! to one texture.
//!
//! The measure and the paint walk a text with the same `Run`, so the layout, the caret and the
//! drawn glyphs agree to the pixel. The proportional faces kern a pair of glyphs (the font's
//! pair adjustment, read by stb_truetype); the code face is monospace and does not.
//!
//! A codepoint no face has never draws as another letter: a few UI symbols (the search icon,
//! the half disc of a running state, the braille spinner) draw as shapes, and any other
//! codepoint draws as an empty box (tofu), two cells of the code face wide for a wide codepoint
//! (CJK, emoji) and one cell for the rest. No CJK or emoji font is bundled: their size. An emoji
//! sequence (joined by U+200D, with a skin tone, a flag, a keycap) is one grapheme by the rule of
//! `ymui.text_wrap.EmojiJoin` and draws as one tofu of two cells, the width a terminal gives it.

const std = @import("std");
const ymui = @import("ymui");
const stb = @import("stb_truetype");
const fonts_data = @import("fonts");

const assert = std.debug.assert;
const TextRole = ymui.metrics.TextRole;

/// The bundled faces: Source Sans 3 Regular and Semibold, and Source Code Pro Regular.
pub const Face = enum(u8) {
    sans,
    sans_bold,
    mono,

    /// The proportional faces kern their pairs; the code face is monospace.
    pub fn kerns(face: Face) bool {
        return switch (face) {
            .sans, .sans_bold => true,
            .mono => false,
        };
    }
};

pub const RoleFont = struct {
    face: Face,
    /// The em size in logical pixels at the ui scale 1.
    size: f32,
};

/// The font of each text role. A theme can give its own table (`Fonts.roles`).
pub const ROLES_DEFAULT: std.EnumArray(TextRole, RoleFont) = .init(.{
    .ui = .{ .face = .sans, .size = 14 },
    .mono = .{ .face = .mono, .size = 13 },
    .small = .{ .face = .sans, .size = 12 },
    .bold = .{ .face = .sans_bold, .size = 14 },
    .h1 = .{ .face = .sans_bold, .size = 22 },
    .h2 = .{ .face = .sans_bold, .size = 18 },
    .h3 = .{ .face = .sans_bold, .size = 16 },
});

/// The em sizes of the glyphs, in physical pixels: a size out of the range is cut to it.
pub const PIXELS_MIN = 6;
pub const PIXELS_MAX = 160;
/// The codepoints one run walks: a longer text is cut, in the measure and the paint alike.
pub const RUN_CODEPOINTS_MAX = 4096;
/// The side of the atlas bitmap, in pixels: one coverage byte each, 1 MiB.
pub const ATLAS_SIDE = 1024;
/// The entries the atlas holds. Past it, or when the bitmap is full, the atlas starts empty.
pub const ENTRIES_MAX = 4096;
/// The largest corner radius of a mask, in physical pixels.
pub const RADIUS_PIXELS_MAX = 128;
/// The empty pixels after each entry, to the right and below: a sample at an entry's edge does
/// not read the next entry.
const PADDING = 1;
/// The largest glyph bitmap side: a larger glyph (only a broken font has one) draws nothing.
const GLYPH_SIDE_MAX = 512;
const REPLACEMENT: u21 = 0xfffd;
/// The parts of one drawn shape: the eight dots of a braille pattern at most.
const SHAPE_PARTS_MAX = 8;

comptime {
    assert(GLYPH_SIDE_MAX + PADDING <= ATLAS_SIDE);
    assert(2 * RADIUS_PIXELS_MAX + PADDING <= ATLAS_SIDE);
    // The widest shape, a tofu of two cells at the largest size, fits a glyph box.
    assert(2 * PIXELS_MAX < GLYPH_SIDE_MAX);
}

pub const Error = error{BadFont};

/// The cells of the code face that a shape takes: two for a wide codepoint.
pub const Cells = enum(u8) {
    one = 1,
    two = 2,

    pub fn count(cells: Cells) f32 {
        return @floatFromInt(@backingInt(cells));
    }
};

/// A UI symbol that no bundled face has: it draws as a shape at any size.
pub const Symbol = enum(u8) {
    /// ⌕ (U+2315), the search icon.
    search,
    /// ◐ (U+25D0), the state of a running call.
    half_disc,
    /// ◧ (U+25E7), the sidebar's toggle: a panel with a line near its left side.
    panel_left,
    /// ◨ (U+25E8), the right pane's toggle: a panel with a line near its right side.
    panel_right,
    /// ⋯ (U+22EF), a menu of more actions: three dots on the middle line.
    ellipsis,
    /// ⤢ (U+2922), expand: a diagonal with a head at each end.
    expand,
    /// ↻ (U+21BB), refresh: an open ring with a head at its start.
    refresh,
    /// ⊟ (U+229F), collapse all: a box with a minus.
    collapse_all,
    /// ⊞ (U+229E), expand all: a box with a plus.
    expand_all,
    /// ☰ (U+2630), the stacked view: a box of three rows.
    stacked,
    /// ◫ (U+25EB), the split view: a box of two columns.
    split,
    /// ↩ (U+21A9), wrap: a line that turns down and back, with a head.
    wrap,
    /// ⊢ (U+22A2), the file tree: a stem with two branches.
    tree,
    /// ⧉ (U+29C9), copy: two boxes, one over the other.
    copy,
    /// ▯ (U+25AF), a file: a page higher than wide.
    file,
};

/// A glyph of a bundled face, by its index in the font.
pub const FaceGlyph = struct {
    face: Face,
    index: u32,
};

/// What draws a codepoint: a glyph of a face, or a shape when no face has it.
pub const Glyph = union(enum) {
    font: FaceGlyph,
    symbol: Symbol,
    /// A braille pattern (U+2800 + dots): bit n is dot n + 1, in the Unicode order.
    braille: u8,
    /// A codepoint that no face has and no shape draws: an empty box, never another letter.
    tofu: Cells,
};

/// A face at an em size in physical pixels, with its line in the same pixels.
pub const Sized = struct {
    face: Face,
    pixels: u16,
    /// The baseline below the top of the line.
    ascent: f32,
    /// The height of one line.
    line: f32,
};

pub const Fonts = struct {
    faces: std.EnumArray(Face, stb.stbtt_fontinfo),
    roles: std.EnumArray(TextRole, RoleFont) = ROLES_DEFAULT,
    /// The advance of a cell of the code face, in its font units: the width of a shape.
    cell_units: f32 = 0,

    /// Reads the bundled faces. The faces point into the program's own bytes, so a copy of the
    /// value stays valid.
    pub fn init() Error!Fonts {
        var fonts: Fonts = .{ .faces = .initUndefined() };
        for (std.enums.values(Face)) |face| {
            const data = face_data(face);
            const offset = stb.stbtt_GetFontOffsetForIndex(data.ptr, 0);
            if (offset < 0) return error.BadFont;
            if (stb.stbtt_InitFont(fonts.faces.getPtr(face), data.ptr, offset) == 0)
                return error.BadFont;
        }
        const mono = fonts.info(.mono);
        const space = stb.stbtt_FindGlyphIndex(mono, ' ');
        if (space <= 0) return error.BadFont;
        var advance_width: c_int = 0;
        var bearing: c_int = 0;
        stb.stbtt_GetGlyphHMetrics(mono, space, &advance_width, &bearing);
        if (advance_width <= 0) return error.BadFont;
        fonts.cell_units = @floatFromInt(advance_width);
        return fonts;
    }

    fn info(fonts: *const Fonts, face: Face) *const stb.stbtt_fontinfo {
        return fonts.faces.getPtrConst(face);
    }

    /// The font of `role` at `pixels_per_logical` (the ui scale times the density).
    pub fn sized(fonts: *const Fonts, role: TextRole, pixels_per_logical: f32) Sized {
        const role_font = fonts.roles.get(role);
        const wanted = @round(role_font.size * pixels_per_logical);
        const pixels: u16 = @intFromFloat(std.math.clamp(wanted, PIXELS_MIN, PIXELS_MAX));
        const face_info = fonts.info(role_font.face);
        const scale = scale_of(face_info, pixels);
        var ascent: c_int = 0;
        var descent: c_int = 0;
        var gap: c_int = 0;
        stb.stbtt_GetFontVMetrics(face_info, &ascent, &descent, &gap);
        return .{
            .face = role_font.face,
            .pixels = pixels,
            .ascent = @as(f32, @floatFromInt(ascent)) * scale,
            .line = @as(f32, @floatFromInt(ascent - descent + gap)) * scale,
        };
    }

    /// The glyph of `codepoint`: from `face`, else from the first other face that has it, else
    /// its shape (a UI symbol), else a tofu box.
    pub fn glyph(fonts: *const Fonts, face: Face, codepoint: u21) Glyph {
        if (fonts.find(face, codepoint)) |index| {
            return .{ .font = .{ .face = face, .index = index } };
        }
        for (std.enums.values(Face)) |other| {
            if (other == face) continue;
            if (fonts.find(other, codepoint)) |index| {
                return .{ .font = .{ .face = other, .index = index } };
            }
        }
        if (shape_glyph(codepoint)) |shape| return shape;
        return .{ .tofu = cells_of(codepoint) };
    }

    fn find(fonts: *const Fonts, face: Face, codepoint: u21) ?u32 {
        const index = stb.stbtt_FindGlyphIndex(fonts.info(face), codepoint);
        if (index <= 0) return null;
        return @intCast(index);
    }

    /// The advance of `item` at the em size `pixels`, in physical pixels.
    pub fn advance(fonts: *const Fonts, item: Glyph, pixels: u16) f32 {
        switch (item) {
            .font => |face_glyph| {
                const face_info = fonts.info(face_glyph.face);
                var advance_width: c_int = 0;
                var bearing: c_int = 0;
                const index: c_int = @intCast(face_glyph.index);
                stb.stbtt_GetGlyphHMetrics(face_info, index, &advance_width, &bearing);
                return @as(f32, @floatFromInt(advance_width)) * scale_of(face_info, pixels);
            },
            .symbol, .braille => return fonts.cell(pixels),
            .tofu => |cells| return fonts.cell(pixels) * cells.count(),
        }
    }

    /// The change of the pen between `previous` and `item` at the em size `pixels`, in
    /// physical pixels: the kerning of a pair of one proportional face, else 0.
    pub fn kern(fonts: *const Fonts, previous: Glyph, item: Glyph, pixels: u16) f32 {
        const left = switch (previous) {
            .font => |face_glyph| face_glyph,
            .symbol, .braille, .tofu => return 0,
        };
        const right = switch (item) {
            .font => |face_glyph| face_glyph,
            .symbol, .braille, .tofu => return 0,
        };
        if (left.face != right.face or !left.face.kerns()) return 0;
        const face_info = fonts.info(left.face);
        const units = stb.stbtt_GetGlyphKernAdvance(
            face_info,
            @intCast(left.index),
            @intCast(right.index),
        );
        return @as(f32, @floatFromInt(units)) * scale_of(face_info, pixels);
    }

    /// The width of a cell of the code face at the em size `pixels`, in physical pixels.
    pub fn cell(fonts: *const Fonts, pixels: u16) f32 {
        return fonts.cell_units * scale_of(fonts.info(.mono), pixels);
    }
};

fn face_data(face: Face) []const u8 {
    return switch (face) {
        .sans => fonts_data.sans,
        .sans_bold => fonts_data.sans_bold,
        .mono => fonts_data.mono,
    };
}

fn scale_of(face_info: *const stb.stbtt_fontinfo, pixels: u16) f32 {
    return stb.stbtt_ScaleForMappingEmToPixels(face_info, @floatFromInt(pixels));
}

/// The shape of a codepoint that the components use and no bundled face has.
fn shape_glyph(codepoint: u21) ?Glyph {
    return switch (codepoint) {
        0x2315 => .{ .symbol = .search },
        0x25d0 => .{ .symbol = .half_disc },
        0x25e7 => .{ .symbol = .panel_left },
        0x25e8 => .{ .symbol = .panel_right },
        0x22ef => .{ .symbol = .ellipsis },
        0x2922 => .{ .symbol = .expand },
        0x21bb => .{ .symbol = .refresh },
        0x229f => .{ .symbol = .collapse_all },
        0x229e => .{ .symbol = .expand_all },
        0x2630 => .{ .symbol = .stacked },
        0x25eb => .{ .symbol = .split },
        0x21a9 => .{ .symbol = .wrap },
        0x22a2 => .{ .symbol = .tree },
        0x29c9 => .{ .symbol = .copy },
        0x25af => .{ .symbol = .file },
        0x2800...0x28ff => .{ .braille = @intCast(codepoint - 0x2800) },
        else => null,
    };
}

/// The codepoint ranges that take two cells: the East Asian wide and fullwidth blocks and the
/// emoji blocks, by their first and last codepoints.
const WIDE_RANGES = [_][2]u21{
    .{ 0x1100, 0x115f }, // Hangul Jamo initials
    .{ 0x231a, 0x231b },
    .{ 0x2329, 0x232a },
    .{ 0x23e9, 0x23ec },
    .{ 0x2614, 0x2615 },
    .{ 0x2648, 0x2653 },
    .{ 0x26a1, 0x26a1 },
    .{ 0x26bd, 0x26be },
    .{ 0x26c4, 0x26c5 },
    .{ 0x26f5, 0x26f5 },
    .{ 0x26fa, 0x26fa },
    .{ 0x26fd, 0x26fd },
    .{ 0x2705, 0x2705 },
    .{ 0x270a, 0x270b },
    .{ 0x2728, 0x2728 },
    .{ 0x274c, 0x274c },
    .{ 0x2753, 0x2755 },
    .{ 0x2795, 0x2797 },
    .{ 0x2b1b, 0x2b1c },
    .{ 0x2e80, 0x303e }, // CJK radicals, symbols and punctuation
    .{ 0x3041, 0x33ff }, // kana, Bopomofo, Hangul Jamo, CJK strokes and compatibility
    .{ 0x3400, 0x4dbf }, // CJK extension A
    .{ 0x4e00, 0x9fff }, // CJK unified ideographs
    .{ 0xa000, 0xa4cf }, // Yi
    .{ 0xa960, 0xa97f }, // Hangul Jamo extended A
    .{ 0xac00, 0xd7a3 }, // Hangul syllables
    .{ 0xf900, 0xfaff }, // CJK compatibility ideographs
    .{ 0xfe10, 0xfe19 }, // vertical forms
    .{ 0xfe30, 0xfe6f }, // CJK compatibility and small forms
    .{ 0xff00, 0xff60 }, // fullwidth forms
    .{ 0xffe0, 0xffe6 },
    .{ 0x16fe0, 0x16fe4 },
    .{ 0x17000, 0x18cff }, // Tangut, Khitan
    .{ 0x1b000, 0x1b2ff }, // kana supplements, Nushu
    .{ 0x1f004, 0x1f004 },
    .{ 0x1f0cf, 0x1f0cf },
    .{ 0x1f18e, 0x1f18e },
    .{ 0x1f191, 0x1f19a },
    .{ 0x1f1e6, 0x1f1ff }, // regional indicators: half of a flag
    .{ 0x1f200, 0x1f2ff }, // enclosed ideographic supplement
    .{ 0x1f300, 0x1f64f }, // pictographs and emoticons
    .{ 0x1f680, 0x1f6ff }, // transport and map symbols
    .{ 0x1f7e0, 0x1f7eb },
    .{ 0x1f90c, 0x1f9ff }, // supplemental symbols and pictographs
    .{ 0x1fa70, 0x1faff }, // symbols and pictographs extended A
    .{ 0x20000, 0x2fffd }, // CJK extensions B to F, compatibility supplement
    .{ 0x30000, 0x3fffd }, // CJK extensions G and H
};

/// The cells of a codepoint's tofu box: two for a wide codepoint.
pub fn cells_of(codepoint: u21) Cells {
    for (WIDE_RANGES) |range| {
        if (codepoint < range[0]) return .one;
        if (codepoint <= range[1]) return .two;
    }
    return .one;
}

comptime {
    // `cells_of` stops at the first range past the codepoint: the ranges are in order.
    for (WIDE_RANGES[1..], WIDE_RANGES[0 .. WIDE_RANGES.len - 1]) |range, before| {
        assert(range[0] <= range[1]);
        assert(before[1] < range[0]);
    }
}

/// The codepoint at the start of `bytes` and its length in bytes. A byte that does not start a
/// valid sequence is U+FFFD with the length 1.
pub fn decode(bytes: []const u8) struct { u21, u3 } {
    assert(bytes.len > 0);
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ REPLACEMENT, 1 };
    if (len > bytes.len) return .{ REPLACEMENT, 1 };
    const codepoint = std.unicode.utf8Decode(bytes[0..len]) catch return .{ REPLACEMENT, 1 };
    return .{ codepoint, len };
}

/// A control character, a format character (a zero width space or joiner, a direction
/// mark), a variation selector or a tag has no glyph and no width: it changes how the
/// codepoints around it show, never shows itself.
pub fn is_invisible(codepoint: u21) bool {
    return switch (codepoint) {
        0x00...0x1f, 0x7f...0x9f => true,
        0x200b...0x200f, 0x2028...0x202e, 0x2060...0x2064, 0xfeff => true,
        0xfe00...0xfe0f, 0xe0000...0xe0fff => true,
        else => false,
    };
}

/// A glyph of a run and the pen before it.
pub const Placed = struct {
    glyph: Glyph,
    /// In physical pixels from the start of the text.
    x: f32,
};

/// The glyphs of one line of text, in order. Valid while `fonts` and `bytes` are.
pub const Run = struct {
    fonts: *const Fonts,
    sized: Sized,
    bytes: []const u8,
    index: usize = 0,
    count: u32 = 0,
    /// The pen after the last glyph, in physical pixels: the width of the text so far.
    pen: f32 = 0,
    /// The last glyph, for the kerning of the next one.
    previous: ?Glyph = null,

    pub fn next(run: *Run) ?Placed {
        while (run.index < run.bytes.len and run.count < RUN_CODEPOINTS_MAX) {
            const codepoint, const len = decode(run.bytes[run.index..]);
            run.index += len;
            run.count += 1;
            if (is_invisible(codepoint)) continue;
            const item = run.join_emoji(codepoint, run.fonts.glyph(run.sized.face, codepoint));
            if (run.previous) |previous| {
                run.pen += run.fonts.kern(previous, item, run.sized.pixels);
            }
            const x = run.pen;
            run.pen += run.fonts.advance(item, run.sized.pixels);
            run.previous = item;
            return .{ .glyph = item, .x = x };
        }
        return null;
    }

    /// Takes the codepoints that join `first` into one emoji grapheme. A sequence (a joined
    /// emoji, a skin tone, a flag, a keycap) draws as one tofu of two cells, and so does a
    /// pictograph with the emoji presentation selector, as a terminal draws it. Else `item`
    /// draws alone.
    fn join_emoji(run: *Run, first: u21, item: Glyph) Glyph {
        var join: ymui.text_wrap.EmojiJoin = .init(first);
        // `take` stops at the grapheme limit.
        while (run.index < run.bytes.len and run.count < RUN_CODEPOINTS_MAX) {
            const codepoint, const len = decode(run.bytes[run.index..]);
            if (!join.take(codepoint)) break;
            run.index += len;
            run.count += 1;
        }
        if (join.sequence) return .{ .tofu = .two };
        if (join.presentation and ymui.text_wrap.is_pictographic(first)) return .{ .tofu = .two };
        return item;
    }
};

/// A box of the atlas, in its pixels.
pub const Area = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,

    pub fn is_empty(area: Area) bool {
        return area.width == 0 or area.height == 0;
    }

    /// The smallest area that holds both.
    pub fn join(a: Area, b: Area) Area {
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        const x1 = @max(a.x + a.width, b.x + b.width);
        const y1 = @max(a.y + a.height, b.y + b.height);
        return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
    }
};

pub const Key = union(enum) {
    glyph: struct { glyph: Glyph, pixels: u16 },
    /// A filled disc: the four corners of a rounded fill.
    disc: struct { radius: u16 },
    /// A ring: the four corners of a rounded border.
    ring: struct { radius: u16, width: u16 },
};

/// An entry's box in the atlas, and for a glyph the place of its box from the pen on the
/// baseline (y grows down).
pub const Entry = struct {
    area: Area = .{},
    offset_x: i16 = 0,
    offset_y: i16 = 0,
};

/// The coverage of a pixel whose center is `distance` from the center of a ring with the
/// outer `radius` and the line `width` (null: a filled disc). The edges are antialiased over
/// one pixel.
pub fn ring_coverage(radius: f32, width: ?f32, distance: f32) u8 {
    return @intFromFloat(@round(ring_fraction(radius, width, distance) * 255));
}

fn ring_fraction(radius: f32, width: ?f32, distance: f32) f32 {
    const outer = std.math.clamp(radius - distance + 0.5, 0, 1);
    const inner = if (width) |line| std.math.clamp(radius - line - distance + 0.5, 0, 1) else 0;
    return outer - inner;
}

/// A part of a drawn shape, in physical pixels from the pen on the baseline (y grows down).
const Part = union(enum) {
    /// A ring with the outer radius and the line width; a null width is a filled disc.
    ring: struct { x: f32, y: f32, radius: f32, width: ?f32 },
    /// The left half of a filled disc.
    half_disc: struct { x: f32, y: f32, radius: f32 },
    /// A part of a ring: from the angle `start` (radians, clockwise from the right, y down)
    /// over `sweep`.
    arc: struct { x: f32, y: f32, radius: f32, width: f32, start: f32, sweep: f32 },
    /// A line with round ends.
    segment: struct { x0: f32, y0: f32, x1: f32, y1: f32, width: f32 },
    /// The outline of a box, its line inside the box.
    frame: struct { x0: f32, y0: f32, x1: f32, y1: f32, width: f32 },

    /// The box the part covers, with a pixel of edge around it: left, top, right, bottom.
    fn bounds(part: Part) [4]f32 {
        return switch (part) {
            .ring => |ring| .{
                ring.x - ring.radius - 1,
                ring.y - ring.radius - 1,
                ring.x + ring.radius + 1,
                ring.y + ring.radius + 1,
            },
            .half_disc => |disc| .{
                disc.x - disc.radius - 1,
                disc.y - disc.radius - 1,
                disc.x + 1,
                disc.y + disc.radius + 1,
            },
            .arc => |arc| .{
                arc.x - arc.radius - 1,
                arc.y - arc.radius - 1,
                arc.x + arc.radius + 1,
                arc.y + arc.radius + 1,
            },
            .segment => |line| .{
                @min(line.x0, line.x1) - line.width - 1,
                @min(line.y0, line.y1) - line.width - 1,
                @max(line.x0, line.x1) + line.width + 1,
                @max(line.y0, line.y1) + line.width + 1,
            },
            .frame => |box| .{ box.x0 - 1, box.y0 - 1, box.x1 + 1, box.y1 + 1 },
        };
    }

    /// The covered fraction of the pixel whose center is (x, y).
    fn coverage(part: Part, x: f32, y: f32) f32 {
        switch (part) {
            .ring => |ring| {
                const distance = std.math.hypot(x - ring.x, y - ring.y);
                return ring_fraction(ring.radius, ring.width, distance);
            },
            .half_disc => |disc| {
                const distance = std.math.hypot(x - disc.x, y - disc.y);
                const left = std.math.clamp(disc.x - x + 0.5, 0, 1);
                return ring_fraction(disc.radius, null, distance) * left;
            },
            .arc => |arc| {
                const distance = std.math.hypot(x - arc.x, y - arc.y);
                const angle = std.math.atan2(y - arc.y, x - arc.x);
                const turn = 2 * std.math.pi;
                const from_start = @mod(angle - arc.start, turn);
                if (from_start > arc.sweep) return 0;
                return ring_fraction(arc.radius, arc.width, distance);
            },
            .segment => |line| {
                const dx = line.x1 - line.x0;
                const dy = line.y1 - line.y0;
                const length_squared = dx * dx + dy * dy;
                const along = if (length_squared > 0)
                    std.math.clamp(((x - line.x0) * dx + (y - line.y0) * dy) / length_squared, 0, 1)
                else
                    0;
                const distance = std.math.hypot(x - line.x0 - along * dx, y - line.y0 - along * dy);
                return std.math.clamp(line.width / 2 - distance + 0.5, 0, 1);
            },
            .frame => |box| {
                const outer = box_fraction(box.x0, box.y0, box.x1, box.y1, x, y);
                const inner = box_fraction(
                    box.x0 + box.width,
                    box.y0 + box.width,
                    box.x1 - box.width,
                    box.y1 - box.width,
                    x,
                    y,
                );
                return outer - inner;
            },
        }
    }
};

/// The part of the pixel whose center is (x, y) inside the box.
fn box_fraction(x0: f32, y0: f32, x1: f32, y1: f32, x: f32, y: f32) f32 {
    if (x1 <= x0 or y1 <= y0) return 0;
    const across = std.math.clamp(@min(x + 0.5, x1) - @max(x - 0.5, x0), 0, 1);
    const down = std.math.clamp(@min(y + 0.5, y1) - @max(y - 0.5, y0), 0, 1);
    return across * down;
}

/// The square of an icon shape around the middle of the lowercase letters, inside one cell.
const IconBox = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    fn of(em: f32, cell: f32, middle_x: f32, middle_y: f32) IconBox {
        const half = @min(0.3 * em, cell / 2 - 0.5);
        return .{
            .x0 = middle_x - half,
            .y0 = middle_y - half,
            .x1 = middle_x + half,
            .y1 = middle_y + half,
        };
    }

    fn frame(box: IconBox, width: f32) Part {
        return .{ .frame = .{
            .x0 = box.x0,
            .y0 = box.y0,
            .x1 = box.x1,
            .y1 = box.y1,
            .width = width,
        } };
    }

    fn line(_: IconBox, x0: f32, y0: f32, x1: f32, y1: f32, width: f32) Part {
        return .{ .segment = .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .width = width } };
    }
};

/// The parts of a shape glyph.
const Shape = struct {
    parts: [SHAPE_PARTS_MAX]Part = undefined,
    count: u8 = 0,

    fn add(shape: *Shape, part: Part) void {
        assert(shape.count < SHAPE_PARTS_MAX);
        shape.parts[shape.count] = part;
        shape.count += 1;
    }

    fn items(shape: *const Shape) []const Part {
        return shape.parts[0..shape.count];
    }
};

/// The parts of a shape glyph at the em size `pixels`, in a box of its advance: `cell` is the
/// width of a cell of the code face. The symbols sit on the middle of the lowercase letters.
fn shape_of(item: Glyph, pixels: u16, cell: f32) Shape {
    const em: f32 = @floatFromInt(pixels);
    const line = @max(1, @round(em / 14));
    const middle_x = cell / 2;
    const middle_y = -0.3 * em;
    var shape: Shape = .{};
    switch (item) {
        .font => unreachable,
        .symbol => |symbol| switch (symbol) {
            .half_disc => {
                const radius = @min(0.28 * em, cell / 2 - 0.5);
                shape.add(.{ .ring = .{
                    .x = middle_x,
                    .y = middle_y,
                    .radius = radius,
                    .width = line,
                } });
                shape.add(.{ .half_disc = .{ .x = middle_x, .y = middle_y, .radius = radius } });
            },
            .search => {
                // A lens above to the right, its handle down to the left.
                const radius = 0.2 * em;
                const lens_x = middle_x + 0.08 * em;
                const lens_y = middle_y - 0.08 * em;
                shape.add(.{ .ring = .{
                    .x = lens_x,
                    .y = lens_y,
                    .radius = radius,
                    .width = line,
                } });
                const edge = (radius - line / 2) / std.math.sqrt2;
                shape.add(.{ .segment = .{
                    .x0 = lens_x - edge,
                    .y0 = lens_y + edge,
                    .x1 = middle_x - 0.24 * em,
                    .y1 = middle_y + 0.3 * em,
                    .width = line,
                } });
            },
            .panel_left, .panel_right => {
                const half = @min(0.3 * em, cell / 2 - 0.5);
                const x0 = middle_x - half;
                const x1 = middle_x + half;
                const y0 = middle_y - half;
                const y1 = middle_y + half;
                shape.add(.{ .frame = .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .width = line } });
                const part = 0.38 * (x1 - x0);
                const x = if (symbol == .panel_left) x0 + part else x1 - part;
                shape.add(.{ .segment = .{ .x0 = x, .y0 = y0, .x1 = x, .y1 = y1, .width = line } });
            },
            .ellipsis => {
                const radius = @max(0.75, 0.06 * em);
                const step = @min(0.22 * em, cell / 2 - radius - 0.5);
                for ([3]f32{ -1, 0, 1 }) |place| {
                    shape.add(.{ .ring = .{
                        .x = middle_x + place * step,
                        .y = middle_y,
                        .radius = radius,
                        .width = null,
                    } });
                }
            },
            .expand => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const head = 0.4 * (box.x1 - box.x0);
                shape.add(box.line(box.x0, box.y1, box.x1, box.y0, line));
                shape.add(box.line(box.x1 - head, box.y0, box.x1, box.y0, line));
                shape.add(box.line(box.x1, box.y0, box.x1, box.y0 + head, line));
                shape.add(box.line(box.x0, box.y1 - head, box.x0, box.y1, line));
                shape.add(box.line(box.x0, box.y1, box.x0 + head, box.y1, line));
            },
            .refresh => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const radius = (box.x1 - box.x0) / 2;
                // The ring is open at the top right; the head sits at the start of the gap.
                const start = -0.25 * std.math.pi;
                shape.add(.{ .arc = .{
                    .x = middle_x,
                    .y = middle_y,
                    .radius = radius,
                    .width = line,
                    .start = start,
                    .sweep = 1.6 * std.math.pi,
                } });
                const tip_x = middle_x + (radius - line / 2) * @cos(start);
                const tip_y = middle_y + (radius - line / 2) * @sin(start);
                const head = 0.45 * radius;
                shape.add(box.line(tip_x, tip_y, tip_x, tip_y - head, line));
                shape.add(box.line(tip_x, tip_y, tip_x - head, tip_y, line));
            },
            .collapse_all, .expand_all => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const inset = 0.3 * (box.x1 - box.x0);
                shape.add(box.frame(line));
                shape.add(box.line(box.x0 + inset, middle_y, box.x1 - inset, middle_y, line));
                if (symbol == .expand_all) {
                    shape.add(box.line(middle_x, box.y0 + inset, middle_x, box.y1 - inset, line));
                }
            },
            .stacked => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const third = (box.y1 - box.y0) / 3;
                shape.add(box.frame(line));
                shape.add(box.line(box.x0, box.y0 + third, box.x1, box.y0 + third, line));
                shape.add(box.line(box.x0, box.y1 - third, box.x1, box.y1 - third, line));
            },
            .split => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                shape.add(box.frame(line));
                shape.add(box.line(middle_x, box.y0, middle_x, box.y1, line));
            },
            .wrap => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const top = box.y0 + 0.15 * (box.y1 - box.y0);
                const bottom = box.y1 - 0.2 * (box.y1 - box.y0);
                const head = 0.3 * (box.x1 - box.x0);
                const end = box.x0 + 0.1 * (box.x1 - box.x0);
                shape.add(box.line(box.x0, top, box.x1, top, line));
                shape.add(box.line(box.x1, top, box.x1, bottom, line));
                shape.add(box.line(box.x1, bottom, end, bottom, line));
                shape.add(box.line(end, bottom, end + head, bottom - head, line));
                shape.add(box.line(end, bottom, end + head, bottom + head, line));
            },
            .tree => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const stem = box.x0 + 0.2 * (box.x1 - box.x0);
                shape.add(box.line(stem, box.y0, stem, box.y1, line));
                shape.add(box.line(stem, middle_y, box.x1, middle_y, line));
                shape.add(box.line(stem, box.y1, box.x1, box.y1, line));
                shape.add(box.line(box.x0, box.y0, box.x1, box.y0, line));
            },
            .copy => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const offset = 0.3 * (box.x1 - box.x0);
                shape.add(.{ .frame = .{
                    .x0 = box.x0,
                    .y0 = box.y0,
                    .x1 = box.x1 - offset,
                    .y1 = box.y1 - offset,
                    .width = line,
                } });
                shape.add(.{ .frame = .{
                    .x0 = box.x0 + offset,
                    .y0 = box.y0 + offset,
                    .x1 = box.x1,
                    .y1 = box.y1,
                    .width = line,
                } });
            },
            .file => {
                const box = IconBox.of(em, cell, middle_x, middle_y);
                const side = 0.15 * (box.x1 - box.x0);
                shape.add(.{ .frame = .{
                    .x0 = box.x0 + side,
                    .y0 = box.y0 - side,
                    .x1 = box.x1 - side,
                    .y1 = box.y1 + side,
                    .width = line,
                } });
            },
        },
        .braille => |dots| {
            const radius = @max(0.75, 0.065 * em);
            const columns = [2]f32{ 0.32 * cell, 0.68 * cell };
            const rows = [4]f32{ -0.67 * em, -0.45 * em, -0.23 * em, -0.01 * em };
            // Dots 1 to 3 down the left column, 4 to 6 down the right one, then 7 and 8 below.
            const places = [8][2]u2{
                .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 1, 0 },
                .{ 1, 1 }, .{ 1, 2 }, .{ 0, 3 }, .{ 1, 3 },
            };
            for (places, 0..) |place, bit| {
                if (dots & (@as(u8, 1) << @intCast(bit)) == 0) continue;
                shape.add(.{ .ring = .{
                    .x = columns[place[0]],
                    .y = rows[place[1]],
                    .radius = radius,
                    .width = null,
                } });
            }
        },
        .tofu => |cells| {
            const margin = @max(1, @round(0.08 * em));
            shape.add(.{ .frame = .{
                .x0 = margin,
                .y0 = @round(-0.72 * em),
                .x1 = cell * cells.count() - margin,
                .y1 = @round(0.04 * em),
                .width = @max(1, @round(em / 16)),
            } });
        },
    }
    return shape;
}

pub const Atlas = struct {
    /// One coverage byte per pixel, row after row, ATLAS_SIDE × ATLAS_SIDE.
    pixels: []u8,
    entries: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    /// The shelf packer: entries go left to right on a shelf as high as its highest entry.
    shelf_x: u16 = 0,
    shelf_y: u16 = 0,
    shelf_height: u16 = 0,
    /// The area written since the last `take_dirty`.
    dirty: ?Area = null,
    /// How many times the atlas started empty again.
    resets: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Atlas {
        const pixels = try gpa.alloc(u8, ATLAS_SIDE * ATLAS_SIDE);
        errdefer gpa.free(pixels);
        @memset(pixels, 0);
        var atlas: Atlas = .{ .pixels = pixels };
        try atlas.entries.ensureTotalCapacity(gpa, ENTRIES_MAX);
        return atlas;
    }

    pub fn deinit(atlas: *Atlas, gpa: std.mem.Allocator) void {
        atlas.entries.deinit(gpa);
        gpa.free(atlas.pixels);
        atlas.* = undefined;
    }

    /// The whole bitmap goes to the texture again: a new texture, or a reset.
    pub fn mark_all_dirty(atlas: *Atlas) void {
        atlas.dirty = .{ .width = ATLAS_SIDE, .height = ATLAS_SIDE };
    }

    /// The area to upload before the next draw from the atlas, if one changed.
    pub fn take_dirty(atlas: *Atlas) ?Area {
        defer atlas.dirty = null;
        return atlas.dirty;
    }

    /// The entry of `item` at the em size `pixels`; drawn on the first ask. A glyph with no
    /// pixels (a space) has an empty area.
    pub fn glyph(atlas: *Atlas, fonts: *const Fonts, item: Glyph, pixels: u16) Entry {
        const key: Key = .{ .glyph = .{ .glyph = item, .pixels = pixels } };
        if (atlas.entries.get(key)) |entry| return entry;
        atlas.room_for_one();
        const entry = switch (item) {
            .font => |face_glyph| atlas.draw_face_glyph(fonts, face_glyph, pixels),
            .symbol, .braille, .tofu => shape: {
                const shape = shape_of(item, pixels, fonts.cell(pixels));
                break :shape atlas.draw_shape(shape);
            },
        };
        atlas.entries.putAssumeCapacity(key, entry);
        return entry;
    }

    fn draw_face_glyph(atlas: *Atlas, fonts: *const Fonts, item: FaceGlyph, pixels: u16) Entry {
        const face_info = fonts.info(item.face);
        const scale = scale_of(face_info, pixels);
        const index: c_int = @intCast(item.index);
        var x0: c_int = 0;
        var y0: c_int = 0;
        var x1: c_int = 0;
        var y1: c_int = 0;
        stb.stbtt_GetGlyphBitmapBox(face_info, index, scale, scale, &x0, &y0, &x1, &y1);
        var entry: Entry = .{};
        const width = x1 - x0;
        const height = y1 - y0;
        const fits = width > 0 and height > 0 and
            width <= GLYPH_SIDE_MAX and height <= GLYPH_SIDE_MAX;
        if (fits) {
            entry = .{
                .area = atlas.reserve(@intCast(width), @intCast(height)),
                .offset_x = std.math.cast(i16, x0) orelse 0,
                .offset_y = std.math.cast(i16, y0) orelse 0,
            };
            const start = @as(usize, entry.area.y) * ATLAS_SIDE + entry.area.x;
            stb.stbtt_MakeGlyphBitmap(
                face_info,
                atlas.pixels[start..].ptr,
                width,
                height,
                ATLAS_SIDE,
                scale,
                scale,
                index,
            );
            atlas.mark_dirty(entry.area);
        }
        return entry;
    }

    /// The coverage of a shape's parts (the most of them at each pixel) in a box that holds
    /// them all.
    fn draw_shape(atlas: *Atlas, shape: Shape) Entry {
        if (shape.count == 0) return .{};
        var bounds: [4]f32 = shape.parts[0].bounds();
        for (shape.items()[1..]) |part| {
            const more = part.bounds();
            bounds = .{
                @min(bounds[0], more[0]),
                @min(bounds[1], more[1]),
                @max(bounds[2], more[2]),
                @max(bounds[3], more[3]),
            };
        }
        const x0: i32 = @intFromFloat(@floor(bounds[0]));
        const y0: i32 = @intFromFloat(@floor(bounds[1]));
        const width: u16 = @intCast(@as(i32, @intFromFloat(@ceil(bounds[2]))) - x0);
        const height: u16 = @intCast(@as(i32, @intFromFloat(@ceil(bounds[3]))) - y0);
        assert(width > 0 and width <= GLYPH_SIDE_MAX);
        assert(height > 0 and height <= GLYPH_SIDE_MAX);
        const entry: Entry = .{
            .area = atlas.reserve(width, height),
            .offset_x = @intCast(x0),
            .offset_y = @intCast(y0),
        };
        for (0..height) |row| {
            const start = (@as(usize, entry.area.y) + row) * ATLAS_SIDE + entry.area.x;
            const y = @as(f32, @floatFromInt(y0 + @as(i32, @intCast(row)))) + 0.5;
            for (atlas.pixels[start..][0..width], 0..) |*pixel, column| {
                const x = @as(f32, @floatFromInt(x0 + @as(i32, @intCast(column)))) + 0.5;
                var covered: f32 = 0;
                for (shape.items()) |part| covered = @max(covered, part.coverage(x, y));
                pixel.* = @intFromFloat(@round(std.math.clamp(covered, 0, 1) * 255));
            }
        }
        atlas.mark_dirty(entry.area);
        return entry;
    }

    /// A disc of `radius` (at most RADIUS_PIXELS_MAX) in a 2 × radius square.
    pub fn disc(atlas: *Atlas, radius: u16) Entry {
        return atlas.mask(.{ .disc = .{ .radius = radius } }, radius, null);
    }

    /// A ring of `radius` with the line `width` (at most the radius) in a 2 × radius square.
    pub fn ring(atlas: *Atlas, radius: u16, width: u16) Entry {
        assert(width <= radius);
        return atlas.mask(.{ .ring = .{ .radius = radius, .width = width } }, radius, width);
    }

    fn mask(atlas: *Atlas, key: Key, radius: u16, width: ?u16) Entry {
        assert(radius > 0);
        assert(radius <= RADIUS_PIXELS_MAX);
        if (atlas.entries.get(key)) |entry| return entry;
        atlas.room_for_one();
        const side = 2 * radius;
        const entry: Entry = .{ .area = atlas.reserve(side, side) };
        const center: f32 = @floatFromInt(radius);
        const line: ?f32 = if (width) |value| @floatFromInt(value) else null;
        for (0..side) |row| {
            const start = (@as(usize, entry.area.y) + row) * ATLAS_SIDE + entry.area.x;
            const dy = @as(f32, @floatFromInt(row)) + 0.5 - center;
            for (atlas.pixels[start..][0..side], 0..) |*pixel, column| {
                const dx = @as(f32, @floatFromInt(column)) + 0.5 - center;
                pixel.* = ring_coverage(center, line, @sqrt(dx * dx + dy * dy));
            }
        }
        atlas.mark_dirty(entry.area);
        atlas.entries.putAssumeCapacity(key, entry);
        return entry;
    }

    /// Room in the entry table for one more entry: a full table starts the atlas empty.
    fn room_for_one(atlas: *Atlas) void {
        if (atlas.entries.count() >= ENTRIES_MAX) atlas.reset();
    }

    /// A free box of the size on the shelves: a full bitmap starts the atlas empty. The entries
    /// that an earlier call gave are not valid after a reset.
    fn reserve(atlas: *Atlas, width: u16, height: u16) Area {
        assert(width > 0 and height > 0);
        assert(width + PADDING <= ATLAS_SIDE and height + PADDING <= ATLAS_SIDE);
        if (atlas.shelf_x + width + PADDING > ATLAS_SIDE) {
            atlas.shelf_y += atlas.shelf_height;
            atlas.shelf_x = 0;
            atlas.shelf_height = 0;
        }
        if (atlas.shelf_y + height + PADDING > ATLAS_SIDE) atlas.reset();
        const area: Area = .{
            .x = atlas.shelf_x,
            .y = atlas.shelf_y,
            .width = width,
            .height = height,
        };
        atlas.shelf_x += width + PADDING;
        atlas.shelf_height = @max(atlas.shelf_height, height + PADDING);
        assert(area.x + area.width <= ATLAS_SIDE and area.y + area.height <= ATLAS_SIDE);
        return area;
    }

    /// Drops every entry and clears the bitmap. A draw already sent keeps its pixels: the
    /// window uploads the cleared bitmap before the next draw from it.
    fn reset(atlas: *Atlas) void {
        atlas.entries.clearRetainingCapacity();
        atlas.shelf_x = 0;
        atlas.shelf_y = 0;
        atlas.shelf_height = 0;
        @memset(atlas.pixels, 0);
        atlas.mark_all_dirty();
        atlas.resets += 1;
    }

    fn mark_dirty(atlas: *Atlas, area: Area) void {
        atlas.dirty = if (atlas.dirty) |dirty| dirty.join(area) else area;
    }
};
