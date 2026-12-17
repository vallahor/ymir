//! Zig C-ABI declarations for stb_truetype routines compiled in `ui/gui/stb_truetype.c`.

pub const stbtt__buf = extern struct {
    data: [*c]u8 = null,
    cursor: c_int = 0,
    size: c_int = 0,
};

pub const stbtt_fontinfo = extern struct {
    userdata: ?*anyopaque = null,
    data: [*c]u8 = null,
    fontstart: c_int = 0,
    numGlyphs: c_int = 0,
    loca: c_int = 0,
    head: c_int = 0,
    glyf: c_int = 0,
    hhea: c_int = 0,
    hmtx: c_int = 0,
    vhea: c_int = 0,
    vmtx: c_int = 0,
    kern: c_int = 0,
    gpos: c_int = 0,
    svg: c_int = 0,
    index_map: c_int = 0,
    indexToLocFormat: c_int = 0,
    cff: stbtt__buf = .{},
    charstrings: stbtt__buf = .{},
    gsubrs: stbtt__buf = .{},
    subrs: stbtt__buf = .{},
    fontdicts: stbtt__buf = .{},
    fdselect: stbtt__buf = .{},
};

pub extern "c" fn stbtt_GetFontOffsetForIndex(data: [*c]const u8, index: c_int) c_int;
pub extern "c" fn stbtt_InitFont(
    info: *stbtt_fontinfo,
    data: [*c]const u8,
    offset: c_int,
) c_int;
pub extern "c" fn stbtt_FindGlyphIndex(info: *const stbtt_fontinfo, unicode_codepoint: c_int) c_int;
pub extern "c" fn stbtt_ScaleForMappingEmToPixels(info: *const stbtt_fontinfo, pixels: f32) f32;
pub extern "c" fn stbtt_GetFontVMetrics(
    info: *const stbtt_fontinfo,
    ascent: [*c]c_int,
    descent: [*c]c_int,
    lineGap: [*c]c_int,
) void;
pub extern "c" fn stbtt_GetCodepointBox(
    info: *const stbtt_fontinfo,
    codepoint: c_int,
    x0: [*c]c_int,
    y0: [*c]c_int,
    x1: [*c]c_int,
    y1: [*c]c_int,
) c_int;
pub extern "c" fn stbtt_GetGlyphHMetrics(
    info: *const stbtt_fontinfo,
    glyph_index: c_int,
    advanceWidth: [*c]c_int,
    leftSideBearing: [*c]c_int,
) void;
pub extern "c" fn stbtt_GetGlyphKernAdvance(
    info: *const stbtt_fontinfo,
    glyph1: c_int,
    glyph2: c_int,
) c_int;
pub extern "c" fn stbtt_GetGlyphBox(
    info: *const stbtt_fontinfo,
    glyph_index: c_int,
    x0: [*c]c_int,
    y0: [*c]c_int,
    x1: [*c]c_int,
    y1: [*c]c_int,
) c_int;
pub extern "c" fn stbtt_GetGlyphBitmapBoxSubpixel(
    font: *const stbtt_fontinfo,
    glyph: c_int,
    scale_x: f32,
    scale_y: f32,
    shift_x: f32,
    shift_y: f32,
    ix0: [*c]c_int,
    iy0: [*c]c_int,
    ix1: [*c]c_int,
    iy1: [*c]c_int,
) void;
pub extern "c" fn stbtt_MakeGlyphBitmapSubpixel(
    info: *const stbtt_fontinfo,
    output: [*c]u8,
    out_w: c_int,
    out_h: c_int,
    out_stride: c_int,
    scale_x: f32,
    scale_y: f32,
    shift_x: f32,
    shift_y: f32,
    glyph: c_int,
) void;
