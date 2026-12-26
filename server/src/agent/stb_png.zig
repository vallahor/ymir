//! Zig C-ABI declarations for the vendored stb_image / stb_image_resize2 / stb_image_write
//! routines compiled in `server/src/agent/stb_png.c`.

pub const STBIR_RGBA: c_uint = 4;

pub const stbi_write_func = fn (
    context: ?*anyopaque,
    data: ?*anyopaque,
    size: c_int,
) callconv(.c) void;

pub extern "c" fn stbi_info_from_memory(
    buffer: [*c]const u8,
    len: c_int,
    x: [*c]c_int,
    y: [*c]c_int,
    comp: [*c]c_int,
) c_int;

pub extern "c" fn stbi_load_from_memory(
    buffer: [*c]const u8,
    len: c_int,
    x: [*c]c_int,
    y: [*c]c_int,
    channels_in_file: [*c]c_int,
    desired_channels: c_int,
) [*c]u8;

pub extern "c" fn stbi_image_free(retval_from_stbi_load: ?*anyopaque) void;

pub extern "c" fn stbir_resize_uint8_srgb(
    input_pixels: [*c]const u8,
    input_w: c_int,
    input_h: c_int,
    input_stride_in_bytes: i64,
    output_pixels: [*c]u8,
    output_w: c_int,
    output_h: c_int,
    output_stride_in_bytes: i64,
    pixel_type: c_uint,
) [*c]u8;

pub extern "c" fn stbi_write_png_to_func(
    func: ?*const stbi_write_func,
    context: ?*anyopaque,
    w: c_int,
    h: c_int,
    comp: c_int,
    data: ?*const anyopaque,
    stride_in_bytes: isize,
) c_int;
pub extern "c" fn stbi_write_jpg_to_func(
    func: ?*const stbi_write_func,
    context: ?*anyopaque,
    w: c_int,
    h: c_int,
    comp: c_int,
    data: ?*const anyopaque,
    quality: c_int,
) c_int;
