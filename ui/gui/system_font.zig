//! The CoreText face set lives as long as the renderer and its atlas.
pub const available = @import("builtin").os.tag == .macos;
pub const Faces = opaque {};
pub extern fn ym_fonts_open() ?*Faces;
pub extern fn ym_fonts_close(set: *Faces) void;
pub extern fn ym_fonts_face(set: *Faces, kind: c_uint, points: c_uint) c_uint;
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
pub extern fn ym_fonts_advance(set: *Faces, key: u32, px: c_uint) f32;
pub extern fn ym_fonts_pair(set: *Faces, left: u32, right: u32, a: u32, b: u32, px: c_uint) f32;
pub extern fn ym_fonts_draw(
    set: *Faces,
    key: u32,
    px: c_uint,
    limit: c_uint,
    phase: c_uint,
    outlined: *bool,
    box: *[4]i16,
) ?[*]const u8;
