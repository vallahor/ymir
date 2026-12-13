//! The CoreText face set lives as long as the renderer and its atlas.
pub const available = @import("builtin").os.tag == .macos;
pub const Faces = opaque {};
pub const FontCatalog = opaque {};
pub extern fn ym_fonts_open() ?*Faces;
pub extern fn ym_fonts_close(set: *Faces) void;
pub extern fn ym_fonts_set_family(
    set: *Faces,
    code: bool,
    bytes: [*]const u8,
    len: c_uint,
) c_uint;
pub extern fn ym_fonts_face(set: *Faces, kind: c_uint, points: c_uint) c_uint;
pub extern fn ym_fonts_catalog_open() ?*FontCatalog;
pub extern fn ym_fonts_catalog_count(cat: *const FontCatalog) c_uint;
pub extern fn ym_fonts_catalog_name(cat: *const FontCatalog, index: c_uint) ?[*:0]const u8;
pub extern fn ym_fonts_catalog_mono(cat: *const FontCatalog, index: c_uint) bool;
pub extern fn ym_fonts_catalog_close(cat: *FontCatalog) void;
pub extern fn ym_fonts_lookup(set: *Faces, slot: c_uint, scalar: u32) u32;
pub extern fn ym_fonts_sequence(set: *Faces, slot: c_uint, bytes: [*]const u8, len: c_uint) u32;
pub extern fn ym_fonts_metrics(
    set: *Faces,
    slot: c_uint,
    px: c_uint,
    ascent: *f32,
    line: *f32,
    cap: *f32,
    x_height: *f32,
) bool;
pub const DrawFormat = enum(u8) {
    alpha = 0,
    outline = 1,
    rgba = 2,
};

pub extern fn ym_fonts_advance(set: *Faces, key: u32, px: c_uint) f32;
pub extern fn ym_fonts_advance_stats(set: *const Faces, hits: *u64, misses: *u64) void;
pub extern fn ym_fonts_pair(set: *Faces, left: u32, right: u32, a: u32, b: u32, px: c_uint) f32;
pub extern fn ym_fonts_draw(
    set: *Faces,
    key: u32,
    px: c_uint,
    limit: c_uint,
    phase: c_uint,
    format: *DrawFormat,
    box: *[4]i16,
) ?[*]const u8;
