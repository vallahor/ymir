//! The GUI's text: the bundled fonts, the font of each text role, the glyphs of a text and the
//! atlas. stb_truetype reads the fonts and draws the glyphs at the physical pixel size. The
//! atlas keeps the drawn glyphs and the corner masks of the shapes in one coverage bitmap of a
//! fixed size, filled when a glyph or a mask is first asked for; the window uploads what changed
//! to one texture.
//!
//! The measure and the paint walk a text with the same `Run`, so the layout, the caret and the
//! drawn glyphs agree to the pixel. No kerning: a pair's advance is the sum of the two glyphs.

const std = @import("std");
const ymui = @import("ymui");
const stb = @import("stb_truetype");
const fonts_data = @import("fonts");

const assert = std.debug.assert;
const TextRole = ymui.metrics.TextRole;

/// The bundled faces: Source Sans 3 Regular and Semibold, and Source Code Pro Regular.
pub const Face = enum(u8) { sans, sans_bold, mono };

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

comptime {
    assert(GLYPH_SIDE_MAX + PADDING <= ATLAS_SIDE);
    assert(2 * RADIUS_PIXELS_MAX + PADDING <= ATLAS_SIDE);
}

pub const Error = error{BadFont};

/// A glyph of a face, by its index in the font.
pub const Glyph = struct {
    face: Face,
    index: u32,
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
    /// the fallback glyph of `face` (its glyph 0, a box).
    pub fn glyph(fonts: *const Fonts, face: Face, codepoint: u21) Glyph {
        const wanted = substitute(codepoint);
        if (fonts.find(face, wanted)) |index| return .{ .face = face, .index = index };
        for (std.enums.values(Face)) |other| {
            if (other == face) continue;
            if (fonts.find(other, wanted)) |index| return .{ .face = other, .index = index };
        }
        return .{ .face = face, .index = 0 };
    }

    fn find(fonts: *const Fonts, face: Face, codepoint: u21) ?u32 {
        const index = stb.stbtt_FindGlyphIndex(fonts.info(face), codepoint);
        if (index <= 0) return null;
        return @intCast(index);
    }

    /// The advance of `item` at the em size `pixels`, in physical pixels.
    pub fn advance(fonts: *const Fonts, item: Glyph, pixels: u16) f32 {
        const face_info = fonts.info(item.face);
        var advance_width: c_int = 0;
        var bearing: c_int = 0;
        stb.stbtt_GetGlyphHMetrics(face_info, @intCast(item.index), &advance_width, &bearing);
        return @as(f32, @floatFromInt(advance_width)) * scale_of(face_info, pixels);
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

/// A codepoint that the components use and no bundled face has draws as a near one.
fn substitute(codepoint: u21) u21 {
    return switch (codepoint) {
        // ⌕, the search icon.
        0x2315 => '/',
        else => codepoint,
    };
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

/// A control character has no glyph and no width.
fn is_control(codepoint: u21) bool {
    return codepoint < 0x20 or codepoint == 0x7f;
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

    pub fn next(run: *Run) ?Placed {
        while (run.index < run.bytes.len and run.count < RUN_CODEPOINTS_MAX) {
            const codepoint, const len = decode(run.bytes[run.index..]);
            run.index += len;
            run.count += 1;
            if (is_control(codepoint)) continue;
            const item = run.fonts.glyph(run.sized.face, codepoint);
            const x = run.pen;
            run.pen += run.fonts.advance(item, run.sized.pixels);
            return .{ .glyph = item, .x = x };
        }
        return null;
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
    glyph: struct { face: Face, pixels: u16, index: u32 },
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
    const outer = std.math.clamp(radius - distance + 0.5, 0, 1);
    const inner = if (width) |line| std.math.clamp(radius - line - distance + 0.5, 0, 1) else 0;
    return @intFromFloat(@round((outer - inner) * 255));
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
        const key: Key = .{
            .glyph = .{ .face = item.face, .pixels = pixels, .index = item.index },
        };
        if (atlas.entries.get(key)) |entry| return entry;
        atlas.room_for_one();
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
        atlas.entries.putAssumeCapacity(key, entry);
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
