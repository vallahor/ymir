//! CoreText selects and rasterizes system text on macOS. Only the bundled fallback faces
//! go through stb_truetype. The
//! atlas keeps the drawn glyphs and the corner masks of the shapes in one coverage bitmap of a
//! fixed size, filled when a glyph or a mask is first asked for; the window uploads what changed
//! to one texture.
//!
//! The measure and the paint walk a text with the same `Run`, so the layout, the caret and the
//! drawn glyphs agree to the pixel. The proportional faces kern a pair of glyphs (the font's
//! pair adjustment, read by stb_truetype); the code face is monospace and does not.
//!
//! Icons use dedicated faces and never enter the search for a missing text glyph.
//! A joined emoji uses one system glyph if available, else a two-cell missing-glyph box.

const std = @import("std");
const ymui = @import("ymui");
const system = @import("system_font.zig");
const stb = @import("stb_truetype");
const fonts_data = @import("fonts");

const assert = std.debug.assert;
const TextRole = ymui.metrics.TextRole;

/// The bundled faces: Source Sans 3 Regular and Semibold, and Source Code Pro Regular.
pub const Face = enum(u8) {
    sans,
    sans_bold,
    sans_medium,
    mono,

    /// The proportional faces kern their pairs; the code face is monospace.
    pub fn kerns(face: Face) bool {
        return switch (face) {
            .sans, .sans_medium, .sans_bold => true,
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
    .medium = .{ .face = .sans_medium, .size = 14 },
    .mono = .{ .face = .mono, .size = 13 },
    .small = .{ .face = .sans, .size = 12 },
    .bold = .{ .face = .sans_bold, .size = 14 },
    .h1 = .{ .face = .sans_bold, .size = 20 },
    .h2 = .{ .face = .sans_bold, .size = 18 },
    .h3 = .{ .face = .sans_bold, .size = 16 },
});

/// The em sizes of the glyphs, in physical pixels: a size out of the range is cut to it.
pub const PIXELS_MIN = 6;
pub const PIXELS_MAX = 160;
/// The codepoints one run walks: a longer text is cut, in the measure and the paint alike.
pub const RUN_CODEPOINTS_MAX = 4096;
/// The side of one coverage page of the atlas, in pixels: one coverage byte each, 1 MiB.
pub const ATLAS_SIDE = 1024;
/// The coverage pages the atlas grows to. When all are full, the least recently used page
/// gives up its entries; the other pages keep theirs.
pub const ATLAS_PAGES_MAX = 8;
/// The side of the RGBA32 color-emoji atlas bitmap, in pixels: 4 bytes each, 1 MiB.
pub const COLOR_ATLAS_SIDE = 512;
/// The entries the atlas holds. Past it, the least recently used page gives up its entries.
pub const ENTRIES_MAX = 16384;
/// The largest corner radius of a mask, in physical pixels.
pub const RADIUS_PIXELS_MAX = 128;
/// The empty pixels after each entry, to the right and below: a sample at an entry's edge does
/// not read the next entry.
const PADDING = 1;
/// The largest glyph bitmap side: a larger glyph (only a broken font has one) draws nothing.
pub const GLYPH_SIDE_MAX = 512;
/// The largest color glyph bitmap side that fits in the color-emoji atlas with padding.
pub const COLOR_GLYPH_SIDE_MAX = COLOR_ATLAS_SIDE - PADDING;
const REPLACEMENT: u21 = 0xfffd;
pub const TURN_STEPS = 32;
/// The largest side of a turned icon bitmap: a larger icon draws unturned.
const TURN_SIDE_MAX = 256;
comptime {
    assert(TURN_STEPS == 1 << @bitSizeOf(u5));
}
/// The parts of one drawn shape: the eight dots of a braille pattern at most.
const SHAPE_PARTS_MAX = 8;

comptime {
    assert(GLYPH_SIDE_MAX + PADDING <= ATLAS_SIDE);
    assert(COLOR_GLYPH_SIDE_MAX + PADDING <= COLOR_ATLAS_SIDE);
    assert(2 * RADIUS_PIXELS_MAX + PADDING <= ATLAS_SIDE);
    // `Area.page` is a u8.
    assert(ATLAS_PAGES_MAX > 0 and ATLAS_PAGES_MAX <= 256);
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

pub const IconFace = enum(u8) { lucide, files };

/// A bundled glyph index, or a CoreText face slot above its 16-bit glyph index.
pub const FaceGlyph = struct {
    face: Face,
    index: u32,
};

/// What draws a codepoint: a glyph of a face, or a shape when no face has it.
pub const Glyph = union(enum) {
    font: FaceGlyph,
    /// A braille pattern (U+2800 + dots): bit n is dot n + 1, in the Unicode order.
    braille: u8,
    /// A codepoint that no face has and no shape draws: an empty box, never another letter.
    tofu: Cells,
};

/// A face at an em size in physical pixels, with its line in the same pixels.
pub const Sized = struct {
    /// Zero for bundled fonts. A native slot includes its optical point size.
    slot: u32 = 0,
    face: Face,
    pixels: u16,
    /// The baseline below the top of the line.
    ascent: f32,
    /// The height of one line.
    line: f32,
    /// The capital and lowercase ink bands above the baseline, in physical pixels.
    cap: f32 = 0,
    x_height: f32 = 0,
};

pub const Fonts = struct {
    native: ?*system.Faces = null,

    icon_faces: std.EnumArray(IconFace, stb.stbtt_fontinfo) = .initUndefined(),
    faces: std.EnumArray(Face, stb.stbtt_fontinfo),
    bands: std.EnumArray(Face, struct { cap: f32, x_height: f32 }) = .initUndefined(),
    roles: std.EnumArray(TextRole, RoleFont) = ROLES_DEFAULT,
    /// The advance of a cell of the code face, in its font units: the width of a shape.
    cell_units: f32 = 0,
    /// Counts the family changes. A native slot keeps its number when the family changes, so a
    /// glyph key shaped before the change names a glyph of another face.
    family_generation: u32 = 0,

    pub fn init_system() Error!Fonts {
        var fonts = try init();
        if (system.available) fonts.native = system.ym_fonts_open();
        return fonts;
    }

    pub fn deinit(fonts: *Fonts) void {
        if (system.available) if (fonts.native) |set| system.ym_fonts_close(set);
        fonts.native = null;
    }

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
            const face_info = fonts.info(face);
            fonts.bands.set(face, .{
                .cap = outline_top(face_info, 'H'),
                .x_height = outline_top(face_info, 'x'),
            });
        }
        for (std.enums.values(IconFace)) |face| {
            const bytes: []const u8 = switch (face) {
                .lucide => @embedFile("icons/lucide.ttf"),
                .files => @embedFile("icons/files.ttf"),
            };
            if (stb.stbtt_InitFont(fonts.icon_faces.getPtr(face), bytes.ptr, 0) == 0)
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

    /// Shift the interface roles by the requested size change. Code keeps its own setting.
    pub fn set_interface_size(fonts: *Fonts, size: i32) void {
        assert(size >= 11);
        assert(size <= 20);
        const new_size: f32 = @floatFromInt(size);
        const difference = new_size - ROLES_DEFAULT.get(.ui).size;
        for (std.enums.values(TextRole)) |role| {
            if (role == .mono) continue;
            fonts.roles.getPtr(role).size = ROLES_DEFAULT.get(role).size + difference;
        }
    }

    /// Set the code size in logical pixels before the next measure and paint.
    pub fn set_code_size(fonts: *Fonts, size: i32) void {
        assert(size >= 10);
        assert(size <= 20);
        fonts.roles.getPtr(.mono).size = @floatFromInt(size);
    }

    pub const FamilyResult = struct {
        found: bool = true,
        changed: bool = false,
    };

    /// Set the interface or code font family in CoreText. Empty restores the system default.
    pub fn set_family(fonts: *Fonts, code: bool, name: []const u8) FamilyResult {
        if (system.available) if (fonts.native) |set| {
            const len: c_uint = @intCast(@min(name.len, 127));
            const empty: [1]u8 = .{0};
            const ptr: [*]const u8 = if (len > 0) name.ptr else &empty;
            const bits = system.ym_fonts_set_family(set, code, ptr, len);
            if ((bits & 2) != 0) fonts.family_generation +%= 1;
            return .{
                .found = (bits & 1) != 0,
                .changed = (bits & 2) != 0,
            };
        };
        return .{};
    }

    /// The role at its logical size and the given display density.
    pub fn sized(fonts: *const Fonts, role: TextRole, density: f32) Sized {
        return fonts.sized_scaled(role, 1, density);
    }

    pub fn sized_scaled(fonts: *const Fonts, role: TextRole, ui: f32, density: f32) Sized {
        return fonts.label_font(.{ .role = role }, ui, density);
    }

    pub fn label_font(
        fonts: *const Fonts,
        kind: ymui.metrics.LabelType,
        ui: f32,
        density: f32,
    ) Sized {
        var role_font = fonts.roles.get(kind.role);
        if (kind.style == .stat) {
            // Diff counts use mono ink but keep their fixed em and line.
            role_font = fonts.roles.get(.mono);
            role_font.size = ymui.metrics.TypeStyle.stat.points().?.em;
        }
        const wanted = @round(role_font.size * (ui * density));
        const pixels: u16 = @intFromFloat(std.math.clamp(wanted, PIXELS_MIN, PIXELS_MAX));
        if (system.available) if (fonts.native) |set| {
            const logical_size = @round(role_font.size * ui);
            const points: u32 = @intFromFloat(std.math.clamp(logical_size, PIXELS_MIN, PIXELS_MAX));
            const slot = system.ym_fonts_face(set, native_kind(role_font.face), points);
            var result: Sized = .{
                .slot = slot,
                .face = role_font.face,
                .pixels = pixels,
                .ascent = 0,
                .line = 0,
            };
            if (slot != 0 and system.ym_fonts_metrics(
                set,
                slot,
                pixels,
                &result.ascent,
                &result.line,
                &result.cap,
                &result.x_height,
            ))
                return result;
        };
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
            .cap = fonts.bands.get(role_font.face).cap * scale,
            .x_height = fonts.bands.get(role_font.face).x_height * scale,
        };
    }

    /// The glyph of `codepoint`: from `face`, else from the first other face that has it, else
    /// its shape (a UI symbol), else a tofu box.
    pub fn glyph(fonts: *const Fonts, face: Face, codepoint: u21) Glyph {
        return fonts.glyph_at(face, fonts.default_slot(face), codepoint);
    }

    fn default_slot(fonts: *const Fonts, face: Face) u32 {
        const role: TextRole = switch (face) {
            .sans => .ui,
            .sans_bold => .bold,
            .sans_medium => .medium,
            .mono => .mono,
        };
        if (system.available) if (fonts.native) |set| {
            const size: u32 = @intFromFloat(ROLES_DEFAULT.get(role).size);
            return system.ym_fonts_face(set, native_kind(face), size);
        };
        return 0;
    }

    fn glyph_at(fonts: *const Fonts, face: Face, slot: u32, codepoint: u21) Glyph {
        if (system.available and slot != 0) {
            const key = system.ym_fonts_lookup(fonts.native.?, slot, codepoint);
            if (key != 0) return .{ .font = .{ .face = face, .index = key } };
        }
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
                if (system.available and face_glyph.index > 0xffff)
                    return system.ym_fonts_advance(fonts.native.?, face_glyph.index, pixels);
                const face_info = fonts.info(face_glyph.face);
                var advance_width: c_int = 0;
                var bearing: c_int = 0;
                const index: c_int = @intCast(face_glyph.index);
                stb.stbtt_GetGlyphHMetrics(face_info, index, &advance_width, &bearing);
                return @as(f32, @floatFromInt(advance_width)) * scale_of(face_info, pixels);
            },
            .braille => return fonts.cell(pixels),
            .tofu => |cells| return fonts.cell(pixels) * cells.count(),
        }
    }

    pub const AdvanceStats = struct { hits: u64 = 0, misses: u64 = 0 };

    pub fn advance_stats(fonts: *const Fonts) AdvanceStats {
        var stats: AdvanceStats = .{};
        if (system.available) if (fonts.native) |set| {
            system.ym_fonts_advance_stats(set, &stats.hits, &stats.misses);
        };
        return stats;
    }
    /// The change of the pen between `previous` and `item` at the em size `pixels`, in
    /// physical pixels: the kerning of a pair of one proportional face, else 0.
    pub fn kern(fonts: *const Fonts, previous: Glyph, item: Glyph, pixels: u16) f32 {
        const left = switch (previous) {
            .font => |face_glyph| face_glyph,
            .braille, .tofu => return 0,
        };
        const right = switch (item) {
            .font => |face_glyph| face_glyph,
            .braille, .tofu => return 0,
        };
        // A system glyph ID is local to its CoreText face, never an stb glyph ID.
        if (left.index > 0xffff or right.index > 0xffff) return 0;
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
        if (system.available) if (fonts.native) |set| {
            const space = system.ym_fonts_lookup(set, fonts.default_slot(.mono), ' ');
            if (space != 0) return system.ym_fonts_advance(set, space, pixels);
        };
        return fonts.cell_units * scale_of(fonts.info(.mono), pixels);
    }
};

fn native_kind(face: Face) u32 {
    return switch (face) {
        .sans => 1,
        .sans_bold => 2,
        .mono => 3,
        .sans_medium => 4,
    };
}

fn face_data(face: Face) []const u8 {
    return switch (face) {
        .sans => fonts_data.sans,
        .sans_bold, .sans_medium => fonts_data.sans_bold,
        .mono => fonts_data.mono,
    };
}

fn outline_top(face_info: *const stb.stbtt_fontinfo, scalar: u21) f32 {
    var top: c_int = 0;
    if (stb.stbtt_GetCodepointBox(face_info, scalar, null, null, null, &top) == 0) return 0;
    return @floatFromInt(top);
}

fn scale_of(face_info: *const stb.stbtt_fontinfo, pixels: u16) f32 {
    return stb.stbtt_ScaleForMappingEmToPixels(face_info, @floatFromInt(pixels));
}

/// The shape of a codepoint that the components use and no bundled face has.
fn shape_glyph(codepoint: u21) ?Glyph {
    return switch (codepoint) {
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
    /// Only single scalars participate in native pair positioning.
    previous_scalar: ?u21 = null,

    pub fn next(run: *Run) ?Placed {
        while (run.index < run.bytes.len and run.count < RUN_CODEPOINTS_MAX) {
            const codepoint, const len = decode(run.bytes[run.index..]);
            run.index += len;
            run.count += 1;
            if (is_invisible(codepoint)) {
                run.previous_scalar = null;
                continue;
            }
            const glyph = run.fonts.glyph_at(run.sized.face, run.sized.slot, codepoint);
            const end = run.index;
            const item = run.join_emoji(end - len, codepoint, glyph);
            const single = end == run.index;
            if (run.previous) |previous| {
                if (system.available and run.sized.slot != 0 and run.sized.face.kerns() and
                    previous == .font and item == .font and previous.font.index > 0xffff and
                    item.font.index > 0xffff and single and run.previous_scalar != null)
                {
                    run.pen += system.ym_fonts_pair(
                        run.fonts.native.?,
                        previous.font.index,
                        item.font.index,
                        run.previous_scalar.?,
                        codepoint,
                        run.sized.pixels,
                    );
                } else {
                    run.pen += run.fonts.kern(previous, item, run.sized.pixels);
                }
            }
            run.previous_scalar = if (single) codepoint else null;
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
    fn join_emoji(run: *Run, start: usize, first: u21, item: Glyph) Glyph {
        var join: ymui.text_wrap.EmojiJoin = .init(first);
        // `take` stops at the grapheme limit.
        while (run.index < run.bytes.len and run.count < RUN_CODEPOINTS_MAX) {
            const codepoint, const len = decode(run.bytes[run.index..]);
            if (!join.take(codepoint)) break;
            run.index += len;
            run.count += 1;
        }
        if (join.sequence or (join.presentation and ymui.text_wrap.is_pictographic(first))) {
            if (system.available) if (run.fonts.native) |set| {
                const face = run.sized.face;
                const bytes = run.bytes[start..run.index];
                const count: c_uint = @intCast(bytes.len);
                const key = system.ym_fonts_sequence(set, run.sized.slot, bytes.ptr, count);
                if (key != 0) return .{ .font = .{ .face = face, .index = key } };
            };
            return .{ .tofu = .two };
        }
        return item;
    }
};

/// Which atlas texture holds an area's pixels.
pub const AtlasKind = enum(u8) {
    /// One coverage byte per pixel, tinted by the text or shape color.
    alpha,
    /// Straight RGBA32 color pixels (color emoji), drawn with white RGB and text alpha.
    color,
};

/// A box of the atlas, in its pixels.
pub const Area = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
    kind: AtlasKind = .alpha,
    /// The coverage page of an alpha area (`Atlas.pages`); a color area is on page 0.
    page: u8 = 0,

    pub fn is_empty(area: Area) bool {
        return area.width == 0 or area.height == 0;
    }

    /// The smallest area that holds both.
    pub fn join(a: Area, b: Area) Area {
        assert(a.kind == b.kind);
        assert(a.page == b.page);
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        const x1 = @max(a.x + a.width, b.x + b.width);
        const y1 = @max(a.y + a.height, b.y + b.height);
        return .{
            .x = x0,
            .y = y0,
            .width = x1 - x0,
            .height = y1 - y0,
            .kind = a.kind,
            .page = a.page,
        };
    }
};

/// Quantize only the image origin. The run keeps its unrounded pen for layout.
pub const GlyphPen = struct {
    x: i32,
    phase: u2,
    nearest: i32,

    pub fn at(x: f32) GlyphPen {
        const left = @floor(x);
        const quarter: u3 = @intFromFloat(@round((x - left) * 4));
        return .{
            .x = @as(i32, @intFromFloat(left)) + @intFromBool(quarter == 4),
            .phase = @truncate(quarter),
            .nearest = @intFromFloat(@round(x)),
        };
    }
};

pub const Key = union(enum) {
    icon: struct { face: IconFace, codepoint: u21, pixels: u16, phase: u2 },
    /// A thin icon turned clockwise by `turn` of TURN_STEPS.
    icon_turned: struct { codepoint: u21, pixels: u16, turn: u5 },
    canvas_tile: u128,
    glyph: struct { glyph: Glyph, pixels: u16, phase: u3 },
    /// A filled disc: the four corners of a rounded fill.
    disc: struct { radius: u16 },
    outside_disc: struct { radius: u16 },
    /// A ring: the four corners of a rounded border.
    ring: struct { radius: u16, width: u16 },
};

/// An entry's box in the atlas, and for a glyph the place of its box from the pen on the
/// baseline (y grows down).
pub const Entry = struct {
    area: Area = .{},
    offset_x: i16 = 0,
    offset_y: i16 = 0,
    /// The unrounded distance from a thin icon's baseline to the center of its ink.
    ink_center: f32 = 0,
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
    var shape: Shape = .{};
    switch (item) {
        .font => unreachable,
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

/// The free space of one bitmap: entries go left to right on a shelf as high as its highest
/// entry, and the next shelf starts below it.
const Shelf = struct {
    x: u16 = 0,
    y: u16 = 0,
    height: u16 = 0,

    fn is_empty(shelf: Shelf) bool {
        return shelf.x == 0 and shelf.y == 0 and shelf.height == 0;
    }

    /// The rows the shelves take.
    fn rows(shelf: Shelf) u16 {
        return shelf.y + shelf.height;
    }

    /// Takes a box of the size in a bitmap of `side`; null (and no change) when it is full.
    fn take(shelf: *Shelf, side: u16, width: u16, height: u16) ?[2]u16 {
        assert(width > 0 and height > 0);
        assert(width + PADDING <= side and height + PADDING <= side);
        var next = shelf.*;
        if (next.x + width + PADDING > side) {
            next.y += next.height;
            next.x = 0;
            next.height = 0;
        }
        if (next.y + height + PADDING > side) return null;
        const spot: [2]u16 = .{ next.x, next.y };
        next.x += width + PADDING;
        next.height = @max(next.height, height + PADDING);
        shelf.* = next;
        return spot;
    }
};

pub const Atlas = struct {
    gpa: std.mem.Allocator,
    /// Page 0: one coverage byte per pixel, row after row, ATLAS_SIDE × ATLAS_SIDE. It is
    /// `pages[0]` and lives as long as the atlas.
    pixels: []u8,
    /// The coverage pages, each ATLAS_SIDE × ATLAS_SIDE; pages from `page_count` on have no
    /// bytes yet. A page comes when the pages before it are full.
    pages: [ATLAS_PAGES_MAX][]u8,
    page_count: u8 = 1,
    /// The shelf packer of each page.
    shelves: [ATLAS_PAGES_MAX]Shelf = @splat(.{}),
    /// The area of each page written since its last upload: an upload sends only this box.
    page_dirty: [ATLAS_PAGES_MAX]?Area = @splat(null),
    /// The last use of each page (`use_clock`): the lowest gives way when all pages are full.
    page_used: [ATLAS_PAGES_MAX]u64 = @splat(0),
    use_clock: u64 = 0,
    /// Dedicated RGBA32 color-emoji atlas, allocated lazily on first color glyph.
    color_pixels: ?[]u8 = null,
    entries: std.hash_map.Auto(Key, Entry) = .empty,
    /// The shelf packer for the RGBA32 color-emoji atlas.
    color_shelf_x: u16 = 0,
    color_shelf_y: u16 = 0,
    color_shelf_height: u16 = 0,
    /// The color-atlas area written since the last upload.
    color_dirty: ?Area = null,
    /// How many times the whole atlas started empty again (a font change, or no page to give).
    resets: u32 = 0,
    /// How many times one full page (or the full color atlas) gave up its entries.
    page_evictions: u32 = 0,
    /// Changes to coverage at previously issued coordinates (including resets).
    coverage_generation: u64 = 0,
    /// Generation on the backend texture after the last successful upload.
    uploaded_generation: u64 = 0,
    misses: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Atlas {
        const pixels = try gpa.alloc(u8, ATLAS_SIDE * ATLAS_SIDE);
        errdefer gpa.free(pixels);
        @memset(pixels, 0);
        var pages: [ATLAS_PAGES_MAX][]u8 = undefined;
        for (&pages) |*page| page.* = pixels[0..0];
        pages[0] = pixels;
        var atlas: Atlas = .{ .gpa = gpa, .pixels = pixels, .pages = pages };
        try atlas.entries.ensureTotalCapacity(gpa, ENTRIES_MAX);
        return atlas;
    }

    pub fn deinit(atlas: *Atlas, gpa: std.mem.Allocator) void {
        if (atlas.color_pixels) |color| gpa.free(color);
        atlas.entries.deinit(gpa);
        for (atlas.pages[1..atlas.page_count]) |page| gpa.free(page);
        gpa.free(atlas.pixels);
        atlas.* = undefined;
    }

    /// Call after changing existing coverage in place. New entries only use mark_dirty.
    pub fn mark_all_dirty(atlas: *Atlas) void {
        atlas.coverage_generation += 1;
        atlas.request_full_upload();
    }

    /// A new texture needs all bytes, even when their coverage has not changed.
    pub fn request_full_upload(atlas: *Atlas) void {
        for (0..atlas.page_count) |page| atlas.page_dirty[page] = full_page(@intCast(page));
        if (atlas.color_pixels != null) {
            atlas.color_dirty = .{
                .width = COLOR_ATLAS_SIDE,
                .height = COLOR_ATLAS_SIDE,
                .kind = .color,
            };
        }
    }

    /// The whole of coverage page `page`.
    pub fn full_page(page: u8) Area {
        assert(page < ATLAS_PAGES_MAX);
        return .{ .width = ATLAS_SIDE, .height = ATLAS_SIDE, .kind = .alpha, .page = page };
    }

    /// The first coverage page area to upload before the next draw, if one changed. It stays
    /// until `clear_dirty`: an upload that fails sends it again.
    pub fn next_dirty(atlas: *const Atlas) ?Area {
        for (atlas.page_dirty[0..atlas.page_count]) |dirty| {
            if (dirty) |area| return area;
        }
        return null;
    }

    /// The page of `area` (from `next_dirty`) is on the texture now.
    pub fn clear_dirty(atlas: *Atlas, area: Area) void {
        assert(area.kind == .alpha);
        assert(area.page < atlas.page_count);
        atlas.page_dirty[area.page] = null;
    }

    /// The area to upload before the next draw from the atlas, if one changed.
    pub fn take_dirty(atlas: *Atlas) ?Area {
        const area = atlas.next_dirty() orelse return null;
        atlas.clear_dirty(area);
        return area;
    }

    /// The coverage bytes of page `page`, ATLAS_SIDE × ATLAS_SIDE.
    pub fn page_pixels(atlas: *const Atlas, page: u8) []u8 {
        assert(page < atlas.page_count);
        return atlas.pages[page];
    }

    /// Row `row` of the coverage of `area`.
    pub fn row_of(atlas: *const Atlas, area: Area, row: usize) []u8 {
        assert(area.kind == .alpha);
        assert(row < area.height);
        const start = (@as(usize, area.y) + row) * ATLAS_SIDE + area.x;
        return atlas.page_pixels(area.page)[start..][0..area.width];
    }

    /// The shelf rows in use, over all pages.
    pub fn rows_used(atlas: *const Atlas) u32 {
        var rows: u32 = 0;
        for (atlas.shelves[0..atlas.page_count]) |shelf| rows += shelf.rows();
        return rows;
    }

    /// The color-atlas area to upload before the next draw, if one changed.
    pub fn take_color_dirty(atlas: *Atlas) ?Area {
        defer atlas.color_dirty = null;
        return atlas.color_dirty;
    }

    /// Releases the RGBA32 color-emoji backing buffer and drops its cached entries.
    pub fn release_color(atlas: *Atlas) bool {
        const color = atlas.color_pixels orelse return false;
        atlas.gpa.free(color);
        atlas.color_pixels = null;
        atlas.color_shelf_x = 0;
        atlas.color_shelf_y = 0;
        atlas.color_shelf_height = 0;
        atlas.color_dirty = null;
        var it = atlas.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.area.kind == .color) {
                atlas.entries.removeByPtr(entry.key_ptr);
            }
        }
        atlas.coverage_generation += 1;
        return true;
    }
    /// The entry of `item` at the em size `pixels`; drawn on the first ask. A glyph with no
    /// pixels (a space) has an empty area.
    pub fn glyph(atlas: *Atlas, fonts: *const Fonts, item: Glyph, pixels: u16) Entry {
        return atlas.glyph_at(fonts, item, pixels, .at(0)).entry;
    }

    const GlyphImage = struct { entry: Entry, x: i32 };

    pub fn glyph_at(
        atlas: *Atlas,
        fonts: *const Fonts,
        item: Glyph,
        pixels: u16,
        pen: GlyphPen,
    ) GlyphImage {
        // Phase 4 shares a single integer-positioned mask across all fallback requests.
        var key: Key = .{ .glyph = .{ .glyph = item, .pixels = pixels, .phase = 4 } };
        if (atlas.lookup(key)) |entry| return .{ .entry = entry, .x = pen.nearest };
        if (system.available and item == .font and item.font.index > 0xffff) {
            key.glyph.phase = pen.phase;
            if (atlas.lookup(key)) |entry| return .{ .entry = entry, .x = pen.x };
        }
        var outlined = false;
        atlas.room_for_one();
        const entry = switch (item) {
            .font => |face_glyph| atlas.draw_face_glyph(
                fonts,
                face_glyph,
                pixels,
                pen.phase,
                &outlined,
            ),
            .braille, .tofu => shape: {
                const shape = shape_of(item, pixels, fonts.cell(pixels));
                break :shape atlas.draw_shape(shape);
            },
        };
        if (!outlined) key.glyph.phase = 4;
        atlas.entries.putAssumeCapacity(key, entry);
        return .{ .entry = entry, .x = if (outlined) pen.x else pen.nearest };
    }

    const COVERAGE = coverage: {
        @setEvalBranchQuota(100000);
        var table: [256]u8 = undefined;
        for (&table, 0..) |*out, i| {
            const alpha = @as(f32, @floatFromInt(i)) / 255;
            out.* = @intFromFloat(@round(255 * std.math.pow(f32, alpha, 0.9)));
        }
        break :coverage table;
    };
    fn draw_face_glyph(
        atlas: *Atlas,
        fonts: *const Fonts,
        item: FaceGlyph,
        pixels: u16,
        phase: u2,
        outlined: *bool,
    ) Entry {
        if (system.available and item.index > 0xffff) {
            var box: [4]i16 = undefined;
            var format: system.DrawFormat = .alpha;
            const bitmap = system.ym_fonts_draw(
                fonts.native.?,
                item.index,
                pixels,
                GLYPH_SIDE_MAX,
                phase,
                &format,
                &box,
            ) orelse return .{};
            const width: u16 = @intCast(box[2]);
            const height: u16 = @intCast(box[3]);
            switch (format) {
                .outline, .alpha => {
                    outlined.* = format == .outline;
                    const area = atlas.reserve(width, height);
                    for (0..area.height) |row| {
                        const dst = atlas.row_of(area, row);
                        const src = bitmap[row * area.width ..][0..area.width];
                        @memcpy(dst, src);
                    }
                    atlas.mark_dirty(area);
                    return .{ .area = area, .offset_x = box[0], .offset_y = box[1] };
                },
                .rgba => {
                    outlined.* = false;
                    if (width > COLOR_GLYPH_SIDE_MAX or height > COLOR_GLYPH_SIDE_MAX) return .{};
                    const color_pixels = atlas.ensure_color_pixels() orelse return .{};
                    const area = atlas.reserve_color(width, height);
                    const row_bytes = @as(usize, area.width) * 4;
                    for (0..area.height) |row| {
                        const start =
                            ((@as(usize, area.y) + row) * COLOR_ATLAS_SIDE + area.x) * 4;
                        const dst = color_pixels[start..][0..row_bytes];
                        const src = bitmap[row * row_bytes ..][0..row_bytes];
                        @memcpy(dst, src);
                    }
                    atlas.mark_color_dirty(area);
                    return .{ .area = area, .offset_x = box[0], .offset_y = box[1] };
                },
            }
        }
        return atlas.draw_bitmap(fonts.info(item.face), @intCast(item.index), pixels, 0);
    }

    /// File layers share an em origin. Thin icons instead keep baseline-relative bearings.
    pub fn icon(
        atlas: *Atlas,
        fonts: *const Fonts,
        face: IconFace,
        codepoint: u21,
        pixels: u16,
    ) Entry {
        return atlas.icon_at(fonts, face, codepoint, pixels, 0);
    }

    pub fn icon_at(
        atlas: *Atlas,
        fonts: *const Fonts,
        face: IconFace,
        codepoint: u21,
        pixels: u16,
        phase: u2,
    ) Entry {
        const key: Key = .{ .icon = .{
            .face = face,
            .codepoint = codepoint,
            .pixels = pixels,
            .phase = phase,
        } };
        if (atlas.lookup(key)) |entry| return entry;
        atlas.room_for_one();
        const face_info = fonts.icon_faces.getPtrConst(face);
        const index = stb.stbtt_FindGlyphIndex(face_info, codepoint);
        assert(index > 0); // Only the tables for the embedded fonts reach this path.
        var entry = atlas.draw_bitmap(face_info, index, pixels, phase);
        const scale = scale_of(face_info, pixels);
        switch (face) {
            .lucide => {
                var low: c_int = 0;
                var high: c_int = 0;
                if (stb.stbtt_GetGlyphBox(face_info, index, null, &low, null, &high) != 0) {
                    entry.ink_center = @as(f32, @floatFromInt(low + high)) * scale / 2;
                }
                for (0..entry.area.height) |row| {
                    for (atlas.row_of(entry.area, row)) |*a| a.* = COVERAGE[a.*];
                }
            },
            .files => {
                var ascent: c_int = 0;
                var descent: c_int = 0;
                stb.stbtt_GetFontVMetrics(face_info, &ascent, &descent, null);
                const height = @as(f32, @floatFromInt(ascent + descent)) * scale;
                const baseline = (@as(f32, @floatFromInt(pixels)) + height) / 2;
                entry.offset_y += @intFromFloat(@round(baseline));
            },
        }
        atlas.entries.putAssumeCapacity(key, entry);
        return entry;
    }

    /// A thin icon turned clockwise by `turn` of TURN_STEPS about its center: the em center
    /// across and the ink center down, the point the painter puts at the middle of the slot.
    /// Drawn on the first ask from the unturned bitmap, with bilinear samples.
    pub fn icon_turned(
        atlas: *Atlas,
        fonts: *const Fonts,
        codepoint: u21,
        pixels: u16,
        turn: u5,
    ) Entry {
        assert(turn != 0);
        const key: Key = .{ .icon_turned = .{
            .codepoint = codepoint,
            .pixels = pixels,
            .turn = turn,
        } };
        if (atlas.lookup(key)) |entry| return entry;
        const source = atlas.icon_at(fonts, .lucide, codepoint, pixels, 0);
        const width = source.area.width;
        const height = source.area.height;
        if (source.area.is_empty()) return source;
        if (width > TURN_SIDE_MAX or height > TURN_SIDE_MAX) return source;
        // A reserve below can start the atlas empty: keep the unturned coverage first.
        var buffer: [TURN_SIDE_MAX * TURN_SIDE_MAX]u8 = undefined;
        const coverage = buffer[0 .. @as(usize, width) * height];
        for (0..height) |row| {
            @memcpy(coverage[row * width ..][0..width], atlas.row_of(source.area, row));
        }
        // From the pen on the baseline, y down.
        const center_x = @as(f32, @floatFromInt(pixels)) / 2;
        const center_y = -source.ink_center;
        const left: f32 = @floatFromInt(source.offset_x);
        const top: f32 = @floatFromInt(source.offset_y);
        var reach: f32 = 0;
        for ([_]f32{ left, left + @as(f32, @floatFromInt(width)) }) |x| {
            for ([_]f32{ top, top + @as(f32, @floatFromInt(height)) }) |y| {
                const dx = x - center_x;
                const dy = y - center_y;
                reach = @max(reach, @sqrt(dx * dx + dy * dy));
            }
        }
        const side_float = @ceil(2 * reach) + 2;
        if (side_float > TURN_SIDE_MAX) return source;
        const side: u16 = @intFromFloat(side_float);
        const origin_x = @floor(center_x - side_float / 2);
        const origin_y = @floor(center_y - side_float / 2);
        atlas.room_for_one();
        const entry: Entry = .{
            .area = atlas.reserve(side, side),
            .offset_x = @intFromFloat(origin_x),
            .offset_y = @intFromFloat(origin_y),
            .ink_center = source.ink_center,
        };
        const angle = @as(f32, @floatFromInt(turn)) * (2 * std.math.pi / @as(f32, TURN_STEPS));
        const cos = @cos(angle);
        const sin = @sin(angle);
        for (0..side) |row| {
            const dy = origin_y + @as(f32, @floatFromInt(row)) + 0.5 - center_y;
            for (atlas.row_of(entry.area, row), 0..) |*pixel, column| {
                const dx = origin_x + @as(f32, @floatFromInt(column)) + 0.5 - center_x;
                // A clockwise turn on a y-down grid: sample the point that turns to here.
                const x = center_x + cos * dx + sin * dy - left - 0.5;
                const y = center_y - sin * dx + cos * dy - top - 0.5;
                pixel.* = bilinear(coverage, width, height, x, y);
            }
        }
        atlas.mark_dirty(entry.area);
        atlas.entries.putAssumeCapacity(key, entry);
        return entry;
    }

    /// The coverage at `x`, `y` (pixel centers at whole numbers) between the four nearest
    /// pixels; outside the bitmap is empty.
    fn bilinear(coverage: []const u8, width: u16, height: u16, x: f32, y: f32) u8 {
        assert(coverage.len == @as(usize, width) * height);
        const x0 = @floor(x);
        const y0 = @floor(y);
        const fx = x - x0;
        const fy = y - y0;
        var sum: f32 = 0;
        for ([_]f32{ 0, 1 }, [_]f32{ 1 - fy, fy }) |step_y, weight_y| {
            for ([_]f32{ 0, 1 }, [_]f32{ 1 - fx, fx }) |step_x, weight_x| {
                const column = x0 + step_x;
                const row = y0 + step_y;
                const inside = column >= 0 and row >= 0 and
                    column < @as(f32, @floatFromInt(width)) and
                    row < @as(f32, @floatFromInt(height));
                if (!inside) continue;
                const index = @as(usize, @intFromFloat(row)) * width +
                    @as(usize, @intFromFloat(column));
                sum += weight_x * weight_y * @as(f32, @floatFromInt(coverage[index]));
            }
        }
        return @intFromFloat(@round(std.math.clamp(sum, 0, 255)));
    }

    fn draw_bitmap(
        atlas: *Atlas,
        face_info: *const stb.stbtt_fontinfo,
        index: c_int,
        pixels: u16,
        phase: u2,
    ) Entry {
        const scale = scale_of(face_info, pixels);
        const shift = @as(f32, @floatFromInt(phase)) / 4;
        var x0: c_int = 0;
        var y0: c_int = 0;
        var x1: c_int = 0;
        var y1: c_int = 0;
        stb.stbtt_GetGlyphBitmapBoxSubpixel(
            face_info,
            index,
            scale,
            scale,
            shift,
            0,
            &x0,
            &y0,
            &x1,
            &y1,
        );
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
            stb.stbtt_MakeGlyphBitmapSubpixel(
                face_info,
                atlas.page_pixels(entry.area.page)[start..].ptr,
                width,
                height,
                ATLAS_SIDE,
                scale,
                scale,
                shift,
                0,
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
            const y = @as(f32, @floatFromInt(y0 + @as(i32, @intCast(row)))) + 0.5;
            for (atlas.row_of(entry.area, row), 0..) |*pixel, column| {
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

    /// The outside of a disc. Its lower quarters join a box to a wider surface.
    pub fn outside_disc(atlas: *Atlas, radius: u16) Entry {
        return atlas.mask(.{ .outside_disc = .{ .radius = radius } }, radius, null);
    }

    /// A ring of `radius` with the line `width` (at most the radius) in a 2 × radius square.
    pub fn ring(atlas: *Atlas, radius: u16, width: u16) Entry {
        assert(width <= radius);
        return atlas.mask(.{ .ring = .{ .radius = radius, .width = width } }, radius, width);
    }

    fn mask(atlas: *Atlas, key: Key, radius: u16, width: ?u16) Entry {
        assert(radius > 0);
        assert(radius <= RADIUS_PIXELS_MAX);
        if (atlas.lookup(key)) |entry| return entry;
        atlas.room_for_one();
        const side = 2 * radius;
        const entry: Entry = .{ .area = atlas.reserve(side, side) };
        const center: f32 = @floatFromInt(radius);
        const line: ?f32 = if (width) |value| @floatFromInt(value) else null;
        for (0..side) |row| {
            const dy = @as(f32, @floatFromInt(row)) + 0.5 - center;
            for (atlas.row_of(entry.area, row), 0..) |*pixel, column| {
                const dx = @as(f32, @floatFromInt(column)) + 0.5 - center;
                const alpha = ring_coverage(center, line, @sqrt(dx * dx + dy * dy));
                pixel.* = if (key == .outside_disc) 255 - alpha else alpha;
            }
        }
        atlas.mark_dirty(entry.area);
        atlas.entries.putAssumeCapacity(key, entry);
        return entry;
    }

    /// Store a new coverage tile. It has the same lifetime and reset rules as glyphs.
    pub fn store_canvas_tile(
        atlas: *Atlas,
        hash: u128,
        width: u16,
        height: u16,
        coverage: []const u8,
    ) Area {
        assert(width > 0 and width <= GLYPH_SIDE_MAX);
        assert(height > 0 and height <= GLYPH_SIDE_MAX);
        assert(coverage.len == @as(usize, width) * height);
        const key: Key = .{ .canvas_tile = hash };
        assert(!atlas.entries.contains(key));
        atlas.room_for_one();
        const area = atlas.reserve(width, height);
        for (0..height) |row| {
            @memcpy(atlas.row_of(area, row), coverage[row * width ..][0..width]);
        }
        atlas.mark_dirty(area);
        atlas.entries.putAssumeCapacity(key, .{ .area = area });
        return area;
    }

    /// The entry of `key`, and its page counts as used now.
    /// The entry of `key`, if cached; marks its page as used now.
    pub fn lookup(atlas: *Atlas, key: Key) ?Entry {
        const entry = atlas.entries.get(key) orelse return null;
        atlas.touch(entry.area);
        return entry;
    }

    fn touch(atlas: *Atlas, area: Area) void {
        if (area.kind != .alpha or area.is_empty()) return;
        atlas.use_clock += 1;
        atlas.page_used[area.page] = atlas.use_clock;
    }

    /// Where the ink of `area` starts and ends, in pixels from its left side. A pale edge column
    /// counts for the part that its coverage fills. Null where nothing shows.
    pub fn ink_span(atlas: *const Atlas, area: Area) ?struct { f32, f32 } {
        if (area.is_empty()) return null;
        if (area.kind != .alpha) return .{ 0, @floatFromInt(area.width) };
        var first: usize = area.width;
        var last: usize = 0;
        var first_coverage: u8 = 0;
        var last_coverage: u8 = 0;
        for (0..area.height) |y| for (atlas.row_of(area, y), 0..) |coverage, x| {
            if (coverage == 0) continue;
            if (x < first) first_coverage = 0;
            if (x > last) last_coverage = 0;
            first = @min(first, x);
            last = @max(last, x);
            if (x == first) first_coverage = @max(first_coverage, coverage);
            if (x == last) last_coverage = @max(last_coverage, coverage);
        };
        if (first == area.width) return null;
        const left: f32 = @floatFromInt(first + 1);
        const right: f32 = @floatFromInt(last);
        return .{
            left - @as(f32, @floatFromInt(first_coverage)) / 255,
            right + @as(f32, @floatFromInt(last_coverage)) / 255,
        };
    }

    /// Room in the entry table for one more entry: a full table takes the entries of the least
    /// recently used pages. Only a table full of entries with no page starts the atlas empty.
    fn room_for_one(atlas: *Atlas) void {
        atlas.misses += 1;
        for (0..ATLAS_PAGES_MAX) |_| {
            if (atlas.entries.count() < ENTRIES_MAX) return;
            if (atlas.evict_page() == null) break;
        }
        if (atlas.entries.count() >= ENTRIES_MAX) atlas.reset();
    }

    /// A free box of the size: on a page with room, else on a new page, else on the least
    /// recently used page, emptied. The entries of an emptied page are not valid after it.
    fn reserve(atlas: *Atlas, width: u16, height: u16) Area {
        assert(width > 0 and height > 0);
        assert(width + PADDING <= ATLAS_SIDE and height + PADDING <= ATLAS_SIDE);
        // The newest page first: it holds the open shelf.
        var index: usize = atlas.page_count;
        while (index > 0) {
            index -= 1;
            const page: u8 = @intCast(index);
            if (atlas.shelves[page].take(ATLAS_SIDE, width, height)) |spot|
                return atlas.place(page, spot, width, height);
        }
        // Every page is full: the least recently used one gives up its entries.
        const page = atlas.add_page() orelse atlas.evict_page() orelse empty: {
            atlas.reset();
            break :empty 0;
        };
        const spot = atlas.shelves[page].take(ATLAS_SIDE, width, height) orelse unreachable;
        return atlas.place(page, spot, width, height);
    }

    fn place(atlas: *Atlas, page: u8, spot: [2]u16, width: u16, height: u16) Area {
        const area: Area = .{
            .x = spot[0],
            .y = spot[1],
            .width = width,
            .height = height,
            .page = page,
        };
        assert(area.x + area.width <= ATLAS_SIDE and area.y + area.height <= ATLAS_SIDE);
        atlas.touch(area);
        return area;
    }

    /// A new empty page, or null at ATLAS_PAGES_MAX (or with no memory for it).
    fn add_page(atlas: *Atlas) ?u8 {
        if (atlas.page_count >= ATLAS_PAGES_MAX) return null;
        const bytes = atlas.gpa.alloc(u8, ATLAS_SIDE * ATLAS_SIDE) catch return null;
        @memset(bytes, 0);
        const page = atlas.page_count;
        atlas.pages[page] = bytes;
        atlas.shelves[page] = .{};
        atlas.page_dirty[page] = null;
        atlas.page_count += 1;
        return page;
    }
    fn ensure_color_pixels(atlas: *Atlas) ?[]u8 {
        if (atlas.color_pixels) |buf| return buf;
        const buf = atlas.gpa.alloc(u8, COLOR_ATLAS_SIDE * COLOR_ATLAS_SIDE * 4) catch return null;
        @memset(buf, 0);
        atlas.color_pixels = buf;
        atlas.color_dirty = .{
            .width = COLOR_ATLAS_SIDE,
            .height = COLOR_ATLAS_SIDE,
            .kind = .color,
        };
        return buf;
    }

    fn reserve_color(atlas: *Atlas, width: u16, height: u16) Area {
        assert(width > 0 and height > 0);
        assert(width + PADDING <= COLOR_ATLAS_SIDE and height + PADDING <= COLOR_ATLAS_SIDE);
        if (atlas.color_shelf_x + width + PADDING > COLOR_ATLAS_SIDE) {
            atlas.color_shelf_y += atlas.color_shelf_height;
            atlas.color_shelf_x = 0;
            atlas.color_shelf_height = 0;
        }
        if (atlas.color_shelf_y + height + PADDING > COLOR_ATLAS_SIDE) atlas.evict_color();
        const area: Area = .{
            .x = atlas.color_shelf_x,
            .y = atlas.color_shelf_y,
            .width = width,
            .height = height,
            .kind = .color,
        };
        atlas.color_shelf_x += width + PADDING;
        atlas.color_shelf_height = @max(atlas.color_shelf_height, height + PADDING);
        assert(area.x + area.width <= COLOR_ATLAS_SIDE and
            area.y + area.height <= COLOR_ATLAS_SIDE);
        return area;
    }

    /// The page with entries that was used least recently, or null when no page has entries.
    fn lru_page_with_entries(atlas: *const Atlas) ?u8 {
        var victim: ?u8 = null;
        for (0..atlas.page_count) |index| {
            const page: u8 = @intCast(index);
            if (atlas.shelves[page].is_empty()) continue;
            if (victim) |best| {
                if (atlas.page_used[page] >= atlas.page_used[best]) continue;
            }
            victim = page;
        }
        return victim;
    }

    /// Empties the least recently used page with entries: its entries go, the entries of the
    /// other pages stay. The emptied page, or null when no page has entries.
    fn evict_page(atlas: *Atlas) ?u8 {
        const page = atlas.lru_page_with_entries() orelse return null;
        var it = atlas.entries.iterator();
        while (it.next()) |item| {
            const area = item.value_ptr.area;
            if (area.kind == .alpha and !area.is_empty() and area.page == page)
                atlas.entries.removeByPtr(item.key_ptr);
        }
        @memset(atlas.pages[page], 0);
        atlas.shelves[page] = .{};
        atlas.page_used[page] = 0;
        // Pixels at issued coordinates change: the whole page goes up again.
        atlas.page_dirty[page] = full_page(page);
        atlas.coverage_generation += 1;
        atlas.page_evictions += 1;
        return page;
    }

    /// Empties the color atlas: color entries go, coverage entries stay.
    fn evict_color(atlas: *Atlas) void {
        const color = atlas.color_pixels.?;
        var it = atlas.entries.iterator();
        while (it.next()) |item| {
            if (item.value_ptr.area.kind == .color) atlas.entries.removeByPtr(item.key_ptr);
        }
        @memset(color, 0);
        atlas.color_shelf_x = 0;
        atlas.color_shelf_y = 0;
        atlas.color_shelf_height = 0;
        atlas.color_dirty = .{
            .width = COLOR_ATLAS_SIDE,
            .height = COLOR_ATLAS_SIDE,
            .kind = .color,
        };
        atlas.coverage_generation += 1;
        atlas.page_evictions += 1;
    }

    /// Drops every entry and clears every page; the pages stay. A draw already sent keeps its
    /// pixels: the window uploads the cleared pages before the next draw from them.
    pub fn reset(atlas: *Atlas) void {
        atlas.entries.clearRetainingCapacity();
        for (atlas.pages[0..atlas.page_count]) |page| @memset(page, 0);
        atlas.shelves = @splat(.{});
        atlas.page_used = @splat(0);
        atlas.color_shelf_x = 0;
        atlas.color_shelf_y = 0;
        atlas.color_shelf_height = 0;
        if (atlas.color_pixels) |color| @memset(color, 0);
        atlas.mark_all_dirty();
        atlas.resets += 1;
    }

    fn mark_dirty(atlas: *Atlas, area: Area) void {
        assert(area.kind == .alpha);
        assert(area.page < atlas.page_count);
        const slot = &atlas.page_dirty[area.page];
        slot.* = if (slot.*) |dirty| dirty.join(area) else area;
    }

    fn mark_color_dirty(atlas: *Atlas, area: Area) void {
        assert(area.kind == .color);
        atlas.color_dirty = if (atlas.color_dirty) |dirty| dirty.join(area) else area;
    }
};

// reference: src/paint/symbols_test.odin:55
test "gui font: OS fallback resolves hexagon, Hangul, and Georgian without missing-glyph boxes" {
    // skip: OS system font fallback unavailable on this platform.
    if (!system.available) return error.SkipZigTest;
    var fonts = try Fonts.init_system();
    defer fonts.deinit();
    var atlas = try Atlas.init(std.testing.allocator);
    defer atlas.deinit(std.testing.allocator);
    const scalars = [_]u21{
        0x2b21, // ⬡ WHITE HEXAGON (Apple Symbols)
        0xd55c, // 한 Hangul
        0xad6d, // 국 Hangul
        0xc5b4, // 어 Hangul
        0x10d0, // ა Georgian
    };
    for (scalars) |scalar| {
        const item = fonts.glyph(.sans, scalar);
        try std.testing.expect(item == .font);
        try std.testing.expect(fonts.advance(item, 20) > 0);
        const area = atlas.glyph(&fonts, item, 20).area;
        try std.testing.expect(!area.is_empty());
        var covered: u32 = 0;
        for (0..area.height) |row| {
            for (atlas.row_of(area, row)) |pixel| covered += pixel;
        }
        try std.testing.expect(covered > 0);
    }
}
