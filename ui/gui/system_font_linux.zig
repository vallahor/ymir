//! Fontconfig, FreeType and HarfBuzz faces for `system_font.zig` on Linux. The three shared
//! libraries load at run time (`std.DynLib`); a system that lacks one of them has no native
//! set, and the renderer keeps its bundled faces.
//!
//! - Fontconfig picks the family faces, the fallback face for a scalar and the catalog.
//! - FreeType loads the faces, gives design advances and metrics, and rasterizes glyphs,
//!   with color bitmap strikes scaled to the asked size.
//! - HarfBuzz shapes joined emoji and simple pairs, from the same font file.

const std = @import("std");
const system_font = @import("system_font.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.system_font);

const Kind = system_font.Kind;
const Metrics = system_font.Metrics;
const DrawFormat = system_font.DrawFormat;
const CatalogBuilder = system_font.CatalogBuilder;
const BITMAP_SIDE_MAX = system_font.BITMAP_SIDE_MAX;

/// Open faces at one time: base styles, fallbacks and the faces a set holds.
const FACES_MAX = 96;
/// Bytes of a font file path, with the terminating zero.
const PATH_MAX = 1024;
/// Glyphs that the shaper may return for one joined emoji.
const SHAPED_MAX = 64;

const FC_MATCH_PATTERN: c_int = 0;
const FC_RESULT_MATCH: c_int = 0;
const FC_MONO: c_int = 100;
const FC_TRUE: c_int = 1;

const FT_LOAD_NO_SCALE: i32 = 1 << 0;
const FT_LOAD_RENDER: i32 = 1 << 2;
const FT_LOAD_COLOR: i32 = 1 << 20;
const FT_LOAD_TARGET_LIGHT: i32 = 1 << 16;
const FT_FACE_FLAG_SCALABLE: c_long = 1 << 0;
const FT_FACE_FLAG_FIXED_SIZES: c_long = 1 << 1;
const FT_PIXEL_MODE_MONO: u8 = 1;
const FT_PIXEL_MODE_GRAY: u8 = 2;
const FT_PIXEL_MODE_BGRA: u8 = 7;

const HB_DIRECTION_LTR: c_uint = 4;
const HB_FEATURE_GLOBAL_END: c_uint = std.math.maxInt(c_uint);

const FcPattern = opaque {};
const FcConfig = opaque {};
const FcCharSet = opaque {};
const FcObjectSet = opaque {};
const FcFontSet = extern struct {
    nfont: c_int,
    sfont: c_int,
    fonts: ?[*]*FcPattern,
};

const FtLibrary = opaque {};

const FtGeneric = extern struct { data: ?*anyopaque, finalizer: ?*const anyopaque };
const FtVector = extern struct { x: c_long, y: c_long };
const FtBox = extern struct { x_min: c_long, y_min: c_long, x_max: c_long, y_max: c_long };

const FtBitmapSize = extern struct {
    height: c_short,
    width: c_short,
    size: c_long,
    x_ppem: c_long,
    y_ppem: c_long,
};

/// The public head of `FT_FaceRec`.
const FtFace = extern struct {
    num_faces: c_long,
    face_index: c_long,
    face_flags: c_long,
    style_flags: c_long,
    num_glyphs: c_long,
    family_name: ?[*:0]const u8,
    style_name: ?[*:0]const u8,
    num_fixed_sizes: c_int,
    available_sizes: ?[*]const FtBitmapSize,
    num_charmaps: c_int,
    charmaps: ?*anyopaque,
    generic: FtGeneric,
    bbox: FtBox,
    units_per_em: c_ushort,
    ascender: c_short,
    descender: c_short,
    height: c_short,
    max_advance_width: c_short,
    max_advance_height: c_short,
    underline_position: c_short,
    underline_thickness: c_short,
    glyph: *FtGlyphSlot,
    size: ?*anyopaque,
    charmap: ?*anyopaque,
};

const FtGlyphMetrics = extern struct {
    width: c_long,
    height: c_long,
    hori_bearing_x: c_long,
    hori_bearing_y: c_long,
    hori_advance: c_long,
    vert_bearing_x: c_long,
    vert_bearing_y: c_long,
    vert_advance: c_long,
};

const FtBitmap = extern struct {
    rows: c_uint,
    width: c_uint,
    pitch: c_int,
    buffer: ?[*]u8,
    num_grays: c_ushort,
    pixel_mode: u8,
    palette_mode: u8,
    palette: ?*anyopaque,
};

/// The public head of `FT_GlyphSlotRec`.
const FtGlyphSlot = extern struct {
    library: ?*FtLibrary,
    face: ?*FtFace,
    next: ?*FtGlyphSlot,
    glyph_index: c_uint,
    generic: FtGeneric,
    metrics: FtGlyphMetrics,
    linear_hori_advance: c_long,
    linear_vert_advance: c_long,
    advance: FtVector,
    format: c_uint,
    bitmap: FtBitmap,
    bitmap_left: c_int,
    bitmap_top: c_int,
};

const HbBlob = opaque {};
const HbFace = opaque {};
const HbFont = opaque {};
const HbBuffer = opaque {};
const HbFeature = extern struct { tag: u32, value: u32, start: c_uint, end: c_uint };
const HbGlyphInfo = extern struct {
    codepoint: u32,
    mask: u32,
    cluster: u32,
    var1: u32,
    var2: u32,
};
const HbGlyphPosition = extern struct {
    x_advance: i32,
    y_advance: i32,
    x_offset: i32,
    y_offset: i32,
    var1: u32,
};

/// The Fontconfig calls, named as the library exports them.
const Fontconfig = struct {
    FcInitLoadConfigAndFonts: *const fn () callconv(.c) ?*FcConfig,
    FcConfigDestroy: *const fn (*FcConfig) callconv(.c) void,
    FcPatternCreate: *const fn () callconv(.c) ?*FcPattern,
    FcPatternDestroy: *const fn (*FcPattern) callconv(.c) void,
    FcPatternAddString: *const fn (*FcPattern, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    FcPatternAddInteger: *const fn (*FcPattern, [*:0]const u8, c_int) callconv(.c) c_int,
    FcPatternAddBool: *const fn (*FcPattern, [*:0]const u8, c_int) callconv(.c) c_int,
    FcPatternAddCharSet: *const fn (*FcPattern, [*:0]const u8, *FcCharSet) callconv(.c) c_int,
    FcPatternGetString: *const fn (
        *FcPattern,
        [*:0]const u8,
        c_int,
        *?[*:0]const u8,
    ) callconv(.c) c_int,
    FcPatternGetInteger: *const fn (*FcPattern, [*:0]const u8, c_int, *c_int) callconv(.c) c_int,
    FcConfigSubstitute: *const fn (*FcConfig, *FcPattern, c_int) callconv(.c) c_int,
    FcDefaultSubstitute: *const fn (*FcPattern) callconv(.c) void,
    FcFontMatch: *const fn (*FcConfig, *FcPattern, *c_int) callconv(.c) ?*FcPattern,
    FcCharSetCreate: *const fn () callconv(.c) ?*FcCharSet,
    FcCharSetAddChar: *const fn (*FcCharSet, u32) callconv(.c) c_int,
    FcCharSetDestroy: *const fn (*FcCharSet) callconv(.c) void,
    FcObjectSetCreate: *const fn () callconv(.c) ?*FcObjectSet,
    FcObjectSetAdd: *const fn (*FcObjectSet, [*:0]const u8) callconv(.c) c_int,
    FcObjectSetDestroy: *const fn (*FcObjectSet) callconv(.c) void,
    FcFontList: *const fn (*FcConfig, *FcPattern, *FcObjectSet) callconv(.c) ?*FcFontSet,
    FcFontSetDestroy: *const fn (*FcFontSet) callconv(.c) void,
};

/// The FreeType calls.
const FreeType = struct {
    FT_Init_FreeType: *const fn (*?*FtLibrary) callconv(.c) c_int,
    FT_Done_FreeType: *const fn (*FtLibrary) callconv(.c) c_int,
    FT_New_Face: *const fn (*FtLibrary, [*:0]const u8, c_long, *?*FtFace) callconv(.c) c_int,
    FT_Done_Face: *const fn (*FtFace) callconv(.c) c_int,
    FT_Get_Char_Index: *const fn (*FtFace, c_ulong) callconv(.c) c_uint,
    FT_Set_Pixel_Sizes: *const fn (*FtFace, c_uint, c_uint) callconv(.c) c_int,
    FT_Select_Size: *const fn (*FtFace, c_int) callconv(.c) c_int,
    FT_Set_Transform: *const fn (*FtFace, ?*const anyopaque, ?*const FtVector) callconv(.c) void,
    FT_Load_Glyph: *const fn (*FtFace, c_uint, i32) callconv(.c) c_int,
};

/// The HarfBuzz calls.
const HarfBuzz = struct {
    hb_blob_create_from_file: *const fn ([*:0]const u8) callconv(.c) ?*HbBlob,
    hb_blob_destroy: *const fn (*HbBlob) callconv(.c) void,
    hb_face_create: *const fn (*HbBlob, c_uint) callconv(.c) ?*HbFace,
    hb_face_destroy: *const fn (*HbFace) callconv(.c) void,
    hb_font_create: *const fn (*HbFace) callconv(.c) ?*HbFont,
    hb_font_destroy: *const fn (*HbFont) callconv(.c) void,
    hb_font_set_scale: *const fn (*HbFont, c_int, c_int) callconv(.c) void,
    hb_buffer_create: *const fn () callconv(.c) ?*HbBuffer,
    hb_buffer_destroy: *const fn (*HbBuffer) callconv(.c) void,
    hb_buffer_clear_contents: *const fn (*HbBuffer) callconv(.c) void,
    hb_buffer_add_utf8: *const fn (*HbBuffer, [*]const u8, c_int, c_uint, c_int) callconv(.c) void,
    hb_buffer_set_direction: *const fn (*HbBuffer, c_uint) callconv(.c) void,
    hb_buffer_guess_segment_properties: *const fn (*HbBuffer) callconv(.c) void,
    hb_shape: *const fn (*HbFont, *HbBuffer, ?[*]const HbFeature, c_uint) callconv(.c) void,
    hb_buffer_get_glyph_infos: *const fn (*HbBuffer, *c_uint) callconv(.c) ?[*]HbGlyphInfo,
    hb_buffer_get_glyph_positions: *const fn (
        *HbBuffer,
        *c_uint,
    ) callconv(.c) ?[*]HbGlyphPosition,
};

/// Opens `soname` and looks up every field of `Table` by its name.
fn load(comptime Table: type, soname: []const u8, table: *Table) ?std.DynLib {
    var library = std.DynLib.open(soname) catch |err| {
        log.debug("{s}: {t}", .{ soname, err });
        return null;
    };
    const info = @typeInfo(Table).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        @field(table, name) = library.lookup(Field, name) orelse {
            log.debug("{s}: no {s}", .{ soname, name });
            library.close();
            return null;
        };
    }
    return library;
}

const FontconfigLoaded = struct {
    library: std.DynLib,
    calls: Fontconfig,
    config: *FcConfig,

    fn open(loaded: *FontconfigLoaded) bool {
        loaded.library = load(Fontconfig, "libfontconfig.so.1", &loaded.calls) orelse return false;
        loaded.config = loaded.calls.FcInitLoadConfigAndFonts() orelse {
            loaded.library.close();
            return false;
        };
        return true;
    }

    fn close(loaded: *FontconfigLoaded) void {
        loaded.calls.FcConfigDestroy(loaded.config);
        loaded.library.close();
        loaded.* = undefined;
    }
};

/// One open font: its FreeType face and HarfBuzz font, shared by count.
const Record = struct {
    path: [PATH_MAX]u8,
    path_len: u32,
    index: c_int,
    references: u32,
    ft: *FtFace,
    hb: *HbFont,

    fn path_of(record: *const Record) []const u8 {
        return record.path[0..record.path_len];
    }
};

pub const Library = struct {
    fontconfig: FontconfigLoaded,
    freetype_library: std.DynLib,
    freetype: FreeType,
    harfbuzz_library: std.DynLib,
    harfbuzz: HarfBuzz,
    ft: *FtLibrary,
    buffer: *HbBuffer,
    records: [FACES_MAX]Record,
    /// Records in use have `references > 0`.
    record_count: u32,

    pub fn init(library: *Library) bool {
        if (!library.fontconfig.open()) return false;
        library.freetype_library = load(FreeType, "libfreetype.so.6", &library.freetype) orelse {
            library.fontconfig.close();
            return false;
        };
        library.harfbuzz_library =
            load(HarfBuzz, "libharfbuzz.so.0", &library.harfbuzz) orelse {
                library.freetype_library.close();
                library.fontconfig.close();
                return false;
            };
        var ft: ?*FtLibrary = null;
        const buffer = library.harfbuzz.hb_buffer_create();
        if (library.freetype.FT_Init_FreeType(&ft) != 0 or ft == null or buffer == null) {
            if (buffer) |made| library.harfbuzz.hb_buffer_destroy(made);
            if (ft) |made| _ = library.freetype.FT_Done_FreeType(made);
            library.harfbuzz_library.close();
            library.freetype_library.close();
            library.fontconfig.close();
            return false;
        }
        library.ft = ft.?;
        library.buffer = buffer.?;
        library.record_count = 0;
        return true;
    }

    pub fn deinit(library: *Library) void {
        for (library.records[0..library.record_count]) |*record| {
            if (record.references > 0) library.close_record(record);
        }
        library.harfbuzz.hb_buffer_destroy(library.buffer);
        _ = library.freetype.FT_Done_FreeType(library.ft);
        library.harfbuzz_library.close();
        library.freetype_library.close();
        library.fontconfig.close();
        library.* = undefined;
    }

    fn close_record(library: *Library, record: *Record) void {
        library.harfbuzz.hb_font_destroy(record.hb);
        _ = library.freetype.FT_Done_Face(record.ft);
        record.references = 0;
    }

    /// The open face of a file, shared when it is open already.
    fn open_file(library: *Library, path: []const u8, index: c_int) ?Face {
        if (path.len + 1 > PATH_MAX) return null;
        if (index < 0) return null;
        var free: ?*Record = null;
        for (library.records[0..library.record_count]) |*record| {
            if (record.references == 0) {
                if (free == null) free = record;
                continue;
            }
            if (record.index == index and std.mem.eql(u8, record.path_of(), path)) {
                record.references += 1;
                return record;
            }
        }
        const record = free orelse record: {
            if (library.record_count == FACES_MAX) return null;
            library.record_count += 1;
            const added = &library.records[library.record_count - 1];
            added.references = 0;
            break :record added;
        };
        @memcpy(record.path[0..path.len], path);
        record.path[path.len] = 0;
        const path_z = record.path[0..path.len :0];
        var ft_face: ?*FtFace = null;
        if (library.freetype.FT_New_Face(library.ft, path_z, index, &ft_face) != 0) return null;
        const ft = ft_face orelse return null;
        const hb = library.harfbuzz_font(path_z, index) orelse {
            _ = library.freetype.FT_Done_Face(ft);
            return null;
        };
        record.* = .{
            .path = record.path,
            .path_len = @intCast(path.len),
            .index = index,
            .references = 1,
            .ft = ft,
            .hb = hb,
        };
        return record;
    }

    fn harfbuzz_font(library: *Library, path: [*:0]const u8, index: c_int) ?*HbFont {
        const hb = &library.harfbuzz;
        const blob = hb.hb_blob_create_from_file(path) orelse return null;
        defer hb.hb_blob_destroy(blob);
        const face = hb.hb_face_create(blob, @intCast(index)) orelse return null;
        defer hb.hb_face_destroy(face);
        return hb.hb_font_create(face);
    }

    /// The face of the best match for `pattern`, which the call destroys.
    fn match(library: *Library, pattern: *FcPattern) ?Face {
        const fc = &library.fontconfig.calls;
        const config = library.fontconfig.config;
        defer fc.FcPatternDestroy(pattern);
        _ = fc.FcConfigSubstitute(config, pattern, FC_MATCH_PATTERN);
        fc.FcDefaultSubstitute(pattern);
        var result: c_int = 0;
        const matched = fc.FcFontMatch(config, pattern, &result) orelse return null;
        defer fc.FcPatternDestroy(matched);
        var file: ?[*:0]const u8 = null;
        if (fc.FcPatternGetString(matched, "file", 0, &file) != FC_RESULT_MATCH) return null;
        var index: c_int = 0;
        if (fc.FcPatternGetInteger(matched, "index", 0, &index) != FC_RESULT_MATCH) index = 0;
        return library.open_file(std.mem.span(file.?), index);
    }

    fn family_pattern(library: *Library, family: [*:0]const u8, kind: Kind) ?*FcPattern {
        const fc = &library.fontconfig.calls;
        const pattern = fc.FcPatternCreate() orelse return null;
        if (fc.FcPatternAddString(pattern, "family", family) == 0 or
            fc.FcPatternAddInteger(pattern, "weight", fontconfig_weight(kind)) == 0)
        {
            fc.FcPatternDestroy(pattern);
            return null;
        }
        return pattern;
    }

    fn family_of(library: *Library, face: Face) ?[]const u8 {
        const name = face.ft.family_name orelse return null;
        _ = library;
        return std.mem.span(name);
    }
};

/// The Fontconfig weight scale: regular 80, medium 100, semibold 180.
fn fontconfig_weight(kind: Kind) c_int {
    return switch (kind) {
        .regular, .mono => 80,
        .medium => 100,
        .semibold => 180,
    };
}

/// A shared open font record.
pub const Face = *Record;

pub const Shaped = struct { face: Face, glyph: u32 };

pub fn open_family(library: *Library, family: []const u8, kind: Kind) ?Face {
    var name_buffer: [system_font.FAMILY_BYTES_MAX + 1]u8 = undefined;
    if (family.len > system_font.FAMILY_BYTES_MAX) return null;
    @memcpy(name_buffer[0..family.len], family);
    name_buffer[family.len] = 0;
    const name = name_buffer[0..family.len :0];
    const pattern = library.family_pattern(name, kind) orelse return null;
    const face = library.match(pattern) orelse return null;
    // Fontconfig always answers with some face; keep it only when it is the family asked.
    const found = library.family_of(face) orelse "";
    if (std.ascii.eqlIgnoreCase(found, family)) return face;
    release(library, face);
    return null;
}

pub fn open_default(library: *Library, kind: Kind) ?Face {
    const family: [*:0]const u8 = if (kind.is_code()) "monospace" else "sans-serif";
    const pattern = library.family_pattern(family, kind) orelse return null;
    if (kind.is_code()) {
        _ = library.fontconfig.calls.FcPatternAddInteger(pattern, "spacing", FC_MONO);
    }
    return library.match(pattern);
}

pub fn retain(_: *Library, face: Face) Face {
    assert(face.references > 0);
    face.references += 1;
    return face;
}

pub fn release(library: *Library, face: Face) void {
    assert(face.references > 0);
    face.references -= 1;
    if (face.references == 0) {
        face.references = 1;
        library.close_record(face);
    }
}

/// Records are shared per file and index, so the record names the face.
pub fn same_face(a: Face, b: Face) bool {
    return a == b;
}

pub fn glyph_index(library: *Library, face: Face, scalar: u21) u32 {
    return library.freetype.FT_Get_Char_Index(face.ft, scalar);
}

pub fn fallback(library: *Library, _: Face, scalar: u21) ?Face {
    const fc = &library.fontconfig.calls;
    const pattern = fc.FcPatternCreate() orelse return null;
    const characters = fc.FcCharSetCreate() orelse {
        fc.FcPatternDestroy(pattern);
        return null;
    };
    defer fc.FcCharSetDestroy(characters);
    _ = fc.FcCharSetAddChar(characters, scalar);
    if (fc.FcPatternAddCharSet(pattern, "charset", characters) == 0) {
        fc.FcPatternDestroy(pattern);
        return null;
    }
    if (system_font.is_emoji_scalar(scalar)) {
        _ = fc.FcPatternAddBool(pattern, "color", FC_TRUE);
    }
    return library.match(pattern);
}

/// The glyphs of `bytes` shaped left to right, with ligatures as the font asks or off.
fn shape(
    library: *Library,
    face: Face,
    bytes: []const u8,
    ligatures: bool,
) struct { []const HbGlyphInfo, []const HbGlyphPosition } {
    const hb = &library.harfbuzz;
    const buffer = library.buffer;
    hb.hb_buffer_clear_contents(buffer);
    hb.hb_buffer_add_utf8(buffer, bytes.ptr, @intCast(bytes.len), 0, @intCast(bytes.len));
    hb.hb_buffer_guess_segment_properties(buffer);
    hb.hb_buffer_set_direction(buffer, HB_DIRECTION_LTR);
    const units: c_int = face.ft.units_per_em;
    hb.hb_font_set_scale(face.hb, units, units);
    const no_ligatures = [_]HbFeature{
        .{ .tag = tag("liga"), .value = 0, .start = 0, .end = HB_FEATURE_GLOBAL_END },
        .{ .tag = tag("clig"), .value = 0, .start = 0, .end = HB_FEATURE_GLOBAL_END },
    };
    if (ligatures) {
        hb.hb_shape(face.hb, buffer, null, 0);
    } else {
        hb.hb_shape(face.hb, buffer, &no_ligatures, no_ligatures.len);
    }
    var info_count: c_uint = 0;
    var position_count: c_uint = 0;
    const infos = hb.hb_buffer_get_glyph_infos(buffer, &info_count) orelse return .{ &.{}, &.{} };
    const positions = hb.hb_buffer_get_glyph_positions(buffer, &position_count) orelse
        return .{ &.{}, &.{} };
    const count = @min(info_count, position_count, SHAPED_MAX);
    return .{ infos[0..count], positions[0..count] };
}

fn tag(comptime name: *const [4]u8) u32 {
    return std.mem.readInt(u32, name, .big);
}

fn shape_one(library: *Library, face: Face, bytes: []const u8) u32 {
    const infos, _ = shape(library, face, bytes, true);
    if (infos.len != 1) return 0;
    return infos[0].codepoint;
}

pub fn sequence(library: *Library, base: Face, bytes: []const u8) ?Shaped {
    const own = shape_one(library, base, bytes);
    if (own != 0) return .{ .face = retain(library, base), .glyph = own };
    const view = std.unicode.Utf8View.init(bytes) catch return null;
    var scalars = view.iterator();
    const first = scalars.nextCodepoint() orelse return null;
    const other = fallback(library, base, first) orelse return null;
    const glyph = shape_one(library, other, bytes);
    if (glyph == 0) {
        release(library, other);
        return null;
    }
    return .{ .face = other, .glyph = glyph };
}

/// The FreeType size and units of a face; a bitmap-only face answers at its first strike.
fn unscaled_advance(library: *Library, face: Face, glyph: u16) ?f64 {
    const ft = face.ft;
    if (ft.units_per_em == 0) return null;
    if (library.freetype.FT_Load_Glyph(ft, glyph, FT_LOAD_NO_SCALE) != 0) return null;
    const advance: f64 = @floatFromInt(ft.glyph.metrics.hori_advance);
    return advance / @as(f64, @floatFromInt(ft.units_per_em));
}

fn strike_advance(library: *Library, face: Face, glyph: u16) f64 {
    const ft = face.ft;
    const strike = nearest_strike(ft, 0) orelse return 0;
    if (library.freetype.FT_Select_Size(ft, strike.index) != 0) return 0;
    if (library.freetype.FT_Load_Glyph(ft, glyph, FT_LOAD_COLOR) != 0) return 0;
    const advance: f64 = @floatFromInt(ft.glyph.advance.x);
    return advance / 64 / strike.ppem;
}

pub fn design_advance(library: *Library, face: Face, glyph: u16) f64 {
    if ((face.ft.face_flags & FT_FACE_FLAG_SCALABLE) != 0) {
        if (unscaled_advance(library, face, glyph)) |advance| return advance;
    }
    return strike_advance(library, face, glyph);
}

/// The height of a letter's top above the baseline, in em.
fn letter_top(library: *Library, face: Face, letter: u21) ?f64 {
    const glyph = glyph_index(library, face, letter);
    if (glyph == 0) return null;
    if (library.freetype.FT_Load_Glyph(face.ft, glyph, FT_LOAD_NO_SCALE) != 0) return null;
    const top: f64 = @floatFromInt(face.ft.glyph.metrics.hori_bearing_y);
    return top / @as(f64, @floatFromInt(face.ft.units_per_em));
}

pub fn metrics(library: *Library, face: Face) ?Metrics {
    const ft = face.ft;
    if (ft.units_per_em == 0) return null;
    const em: f64 = @floatFromInt(ft.units_per_em);
    const ascent = @as(f64, @floatFromInt(ft.ascender)) / em;
    const descent = @as(f64, @floatFromInt(ft.descender)) / em;
    const height = @as(f64, @floatFromInt(ft.height)) / em;
    const scalable = (ft.face_flags & FT_FACE_FLAG_SCALABLE) != 0;
    const top_h = if (scalable) letter_top(library, face, 'H') else null;
    const top_x = if (scalable) letter_top(library, face, 'x') else null;
    const cap = top_h orelse (ascent * 0.7);
    const x_height = top_x orelse (ascent * 0.5);
    return .{
        .ascent = ascent,
        .line = @max(height, ascent - descent),
        .cap = cap,
        .x_height = x_height,
    };
}

/// The pen adjustment of a pair that shapes to the same two glyphs with no offsets.
pub fn pair_em(library: *Library, face: Face, left: u16, right: u16, a: u21, b: u21) f32 {
    var bytes: [8]u8 = undefined;
    const first = std.unicode.utf8Encode(a, &bytes) catch return 0;
    const second = std.unicode.utf8Encode(b, bytes[first..]) catch return 0;
    const infos, const positions = shape(library, face, bytes[0 .. first + second], false);
    if (infos.len != 2) return 0;
    if (infos[0].codepoint != left or infos[1].codepoint != right) return 0;
    if (positions[0].x_offset != 0 or positions[0].y_offset != 0) return 0;
    if (positions[1].x_offset != 0 or positions[1].y_offset != 0) return 0;
    const design = unscaled_advance(library, face, left) orelse return 0;
    const units: f64 = @floatFromInt(face.ft.units_per_em);
    const shaped = @as(f64, @floatFromInt(positions[0].x_advance)) / units;
    return @floatCast(shaped - design);
}

const Strike = struct { index: c_int, ppem: f64 };

/// The bitmap strike nearest to `px` from above (any strike when none is larger).
fn nearest_strike(ft: *const FtFace, px: u32) ?Strike {
    const sizes = ft.available_sizes orelse return null;
    if (ft.num_fixed_sizes <= 0) return null;
    var best: ?Strike = null;
    for (0..@intCast(ft.num_fixed_sizes)) |index| {
        if (sizes[index].y_ppem <= 0) continue;
        const ppem = @as(f64, @floatFromInt(sizes[index].y_ppem)) / 64;
        const candidate: Strike = .{ .index = @intCast(index), .ppem = ppem };
        const known = best orelse {
            best = candidate;
            continue;
        };
        const wanted: f64 = @floatFromInt(px);
        const better = if (known.ppem < wanted) ppem > known.ppem else ppem >= wanted and
            ppem < known.ppem;
        if (better) best = candidate;
    }
    return best;
}

pub fn draw(
    library: *Library,
    face: Face,
    glyph: u16,
    px: u32,
    limit: u32,
    phase: u32,
    scratch: []u8,
    box: *[4]i16,
) ?DrawFormat {
    assert(phase < 4);
    const ft = face.ft;
    const freetype = &library.freetype;
    const scalable = (ft.face_flags & FT_FACE_FLAG_SCALABLE) != 0;
    if (!scalable and (ft.face_flags & FT_FACE_FLAG_FIXED_SIZES) != 0) {
        return draw_strike(library, face, glyph, px, limit, scratch, box);
    }
    if (freetype.FT_Set_Pixel_Sizes(ft, 0, px) != 0) return null;
    // A quarter pixel is 16 in 26.6 fixed point.
    const shift: FtVector = .{ .x = @intCast(phase * 16), .y = 0 };
    freetype.FT_Set_Transform(ft, null, &shift);
    defer freetype.FT_Set_Transform(ft, null, null);
    const flags = FT_LOAD_RENDER | FT_LOAD_TARGET_LIGHT | FT_LOAD_COLOR;
    if (freetype.FT_Load_Glyph(ft, glyph, flags) != 0) return null;
    const slot = ft.glyph;
    const bitmap = &slot.bitmap;
    const width = bitmap.width;
    const height = bitmap.rows;
    if (width == 0 or height == 0 or width > limit or height > limit) return null;
    const source = bitmap.buffer orelse return null;
    const pitch: usize = @abs(bitmap.pitch);
    box.* = .{
        @intCast(std.math.clamp(slot.bitmap_left, -32767, 32767)),
        @intCast(std.math.clamp(-slot.bitmap_top, -32767, 32767)),
        @intCast(width),
        @intCast(height),
    };
    switch (bitmap.pixel_mode) {
        FT_PIXEL_MODE_GRAY => {
            for (0..height) |row| {
                @memcpy(scratch[row * width ..][0..width], source[row * pitch ..][0..width]);
            }
            return .outline;
        },
        FT_PIXEL_MODE_MONO => {
            for (0..height) |row| for (0..width) |column| {
                const bits = source[row * pitch + column / 8];
                const on = (bits & (@as(u8, 0x80) >> @intCast(column % 8))) != 0;
                scratch[row * width + column] = if (on) 255 else 0;
            };
            return .outline;
        },
        FT_PIXEL_MODE_BGRA => {
            const row_bytes = @as(usize, width) * 4;
            for (0..height) |row| {
                const target = scratch[row * row_bytes ..][0..row_bytes];
                @memcpy(target, source[row * pitch ..][0..row_bytes]);
            }
            system_font.bgra_to_rgba(scratch[0 .. row_bytes * height]);
            return .rgba;
        },
        else => return null,
    }
}

/// A color bitmap strike (an emoji face) scaled from its nearest size to `px`.
fn draw_strike(
    library: *Library,
    face: Face,
    glyph: u16,
    px: u32,
    limit: u32,
    scratch: []u8,
    box: *[4]i16,
) ?DrawFormat {
    const ft = face.ft;
    const strike = nearest_strike(ft, px) orelse return null;
    if (library.freetype.FT_Select_Size(ft, strike.index) != 0) return null;
    if (library.freetype.FT_Load_Glyph(ft, glyph, FT_LOAD_RENDER | FT_LOAD_COLOR) != 0) {
        return null;
    }
    const slot = ft.glyph;
    const bitmap = &slot.bitmap;
    if (bitmap.pixel_mode != FT_PIXEL_MODE_BGRA) return null;
    const source = bitmap.buffer orelse return null;
    const width = bitmap.width;
    const height = bitmap.rows;
    if (width == 0 or height == 0 or width > BITMAP_SIDE_MAX or height > BITMAP_SIDE_MAX) {
        return null;
    }
    const scale = @as(f64, @floatFromInt(px)) / strike.ppem;
    const out_width: u32 = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(width)) * scale)));
    const out_height: u32 =
        @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(height)) * scale)));
    if (out_width > limit or out_height > limit) return null;
    // Tightly packed premultiplied RGBA at the strike size, after the output region.
    const out_bytes = @as(usize, out_width) * out_height * 4;
    const strike_bytes = @as(usize, width) * height * 4;
    if (out_bytes + strike_bytes > scratch.len) return null;
    const packed_strike = scratch[out_bytes..][0..strike_bytes];
    const pitch: usize = @abs(bitmap.pitch);
    for (0..height) |row| {
        const row_bytes = @as(usize, width) * 4;
        const target = packed_strike[row * row_bytes ..][0..row_bytes];
        @memcpy(target, source[row * pitch ..][0..row_bytes]);
    }
    swap_red_blue(packed_strike);
    const pixels = scratch[0..out_bytes];
    system_font.scale_rgba(packed_strike, width, height, pixels, out_width, out_height);
    system_font.unpremultiply_rgba(pixels);
    const left = @as(f64, @floatFromInt(slot.bitmap_left)) * scale;
    const top = @as(f64, @floatFromInt(slot.bitmap_top)) * scale;
    box.* = .{
        @intFromFloat(std.math.clamp(@round(left), -32767, 32767)),
        @intFromFloat(std.math.clamp(@round(-top), -32767, 32767)),
        @intCast(out_width),
        @intCast(out_height),
    };
    return .rgba;
}

fn swap_red_blue(pixels: []u8) void {
    assert(pixels.len % 4 == 0);
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) std.mem.swap(u8, &pixels[index], &pixels[index + 2]);
}

/// Lists the families Fontconfig knows; a family is monospaced when one of its faces is.
pub fn catalog(builder: *CatalogBuilder) bool {
    var loaded: FontconfigLoaded = undefined;
    if (!loaded.open()) return false;
    defer loaded.close();
    const fc = &loaded.calls;
    const pattern = fc.FcPatternCreate() orelse return false;
    defer fc.FcPatternDestroy(pattern);
    const objects = fc.FcObjectSetCreate() orelse return false;
    defer fc.FcObjectSetDestroy(objects);
    if (fc.FcObjectSetAdd(objects, "family") == 0) return false;
    if (fc.FcObjectSetAdd(objects, "spacing") == 0) return false;
    const set = fc.FcFontList(loaded.config, pattern, objects) orelse return false;
    defer fc.FcFontSetDestroy(set);
    const count: usize = @intCast(@max(set.nfont, 0));
    const fonts = set.fonts orelse return true;
    for (fonts[0..count]) |font| {
        var family: ?[*:0]const u8 = null;
        if (fc.FcPatternGetString(font, "family", 0, &family) != FC_RESULT_MATCH) continue;
        var spacing: c_int = 0;
        const has_spacing = fc.FcPatternGetInteger(font, "spacing", 0, &spacing) == FC_RESULT_MATCH;
        const mono = has_spacing and spacing >= FC_MONO;
        builder.add(std.mem.span(family.?), mono) catch |err| switch (err) {
            error.CatalogFull => break,
            error.OutOfMemory => return false,
        };
    }
    return true;
}

test "gui system font linux: the strike nearest from above serves the size" {
    const sizes = [_]FtBitmapSize{
        .{ .height = 0, .width = 0, .size = 0, .x_ppem = 0, .y_ppem = 32 * 64 },
        .{ .height = 0, .width = 0, .size = 0, .x_ppem = 0, .y_ppem = 109 * 64 },
        .{ .height = 0, .width = 0, .size = 0, .x_ppem = 0, .y_ppem = 64 * 64 },
    };
    var face = std.mem.zeroes(FtFace);
    face.num_fixed_sizes = sizes.len;
    face.available_sizes = &sizes;
    try std.testing.expectEqual(0, nearest_strike(&face, 20).?.index);
    try std.testing.expectEqual(2, nearest_strike(&face, 40).?.index);
    try std.testing.expectEqual(1, nearest_strike(&face, 100).?.index);
    try std.testing.expectEqual(1, nearest_strike(&face, 400).?.index);
    face.num_fixed_sizes = 0;
    try std.testing.expectEqual(null, nearest_strike(&face, 20));
}
test "gui system font linux: nearest_strike ignores non-positive y_ppem entries" {
    const zero_sizes = [_]FtBitmapSize{
        .{ .height = 0, .width = 0, .size = 0, .x_ppem = 0, .y_ppem = 0 },
        .{ .height = 0, .width = 0, .size = 0, .x_ppem = 0, .y_ppem = -64 },
    };
    var face = std.mem.zeroes(FtFace);
    face.num_fixed_sizes = zero_sizes.len;
    face.available_sizes = &zero_sizes;
    try std.testing.expectEqual(null, nearest_strike(&face, 20));
    const mixed = [_]FtBitmapSize{
        .{ .height = 0, .width = 0, .size = 0, .x_ppem = 0, .y_ppem = 0 },
        .{ .height = 0, .width = 0, .size = 0, .x_ppem = 0, .y_ppem = 32 * 64 },
    };
    face.num_fixed_sizes = mixed.len;
    face.available_sizes = &mixed;
    try std.testing.expectEqual(@as(c_int, 1), nearest_strike(&face, 20).?.index);
}

test "gui system font linux: weights, tags and channel order" {
    try std.testing.expectEqual(80, fontconfig_weight(.regular));
    try std.testing.expectEqual(180, fontconfig_weight(.semibold));
    try std.testing.expectEqual(0x6c696761, tag("liga"));
    var pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    swap_red_blue(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4, 7, 6, 5, 8 }, &pixels);
}
