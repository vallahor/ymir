//! A PNG larger than `MAX_SIDE` on its long side, scaled down before a model gets it: the model
//! scales it down anyway (Claude to 1568 px on the long edge). Only PNG: stb_image ignores a
//! JPEG's EXIF orientation (a phone photo would turn), and GIF and WebP may move.
//!
//! The codec is stb (server/vendor/stb), the versions that the reference links: the same bytes
//! give the same scaled PNG and the same choice to keep the original.

const std = @import("std");
const Allocator = std.mem.Allocator;
const stb = @import("stb_png");

/// The long side of a scaled image, in pixels.
pub const MAX_SIDE: c_int = 1568;

/// Bytes per pixel of the scaled image.
/// Maximum decoded RGBA bytes accepted before scaling down (64 MiB ≈ 4096 x 4096).
pub const DECODE_BYTES_MAX: u64 = 64 * 1024 * 1024;
const RGBA_BYTES: c_int = 4;

const PNG_SIGNATURE = "\x89PNG\r\n\x1a\n";

/// The PNG bytes that stb_image_write gives, in `arena`.
const Output = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    out_of_memory: bool = false,
};

fn put(context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(context.?));
    if (output.out_of_memory) return;
    const bytes: [*]const u8 = @ptrCast(data.?);
    output.bytes.appendSlice(output.arena, bytes[0..@intCast(size)]) catch |err| switch (err) {
        error.OutOfMemory => output.out_of_memory = true,
    };
}

/// `data` scaled to fit `MAX_SIDE`, as a new PNG in `arena`; null when it stays as it is (not a
/// PNG, small enough, unreadable, or the new file is not smaller).
pub fn shrink(arena: Allocator, data: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.startsWith(u8, data, PNG_SIGNATURE)) return null;
    if (data.len > std.math.maxInt(c_int)) return null;
    const length: c_int = @intCast(data.len);
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    // The size comes from the header before the decode.
    if (stb.stbi_info_from_memory(data.ptr, length, &w, &h, &comp) == 0) return null;
    if (@max(w, h) <= MAX_SIDE or w <= 0 or h <= 0) return null;
    const decoded_bytes =
        @as(u64, @intCast(w)) * @as(u64, @intCast(h)) * @as(u64, RGBA_BYTES);
    if (decoded_bytes > DECODE_BYTES_MAX) return null;
    const pixels = stb.stbi_load_from_memory(data.ptr, length, &w, &h, &comp, RGBA_BYTES);
    defer stb.stbi_image_free(pixels);
    const factor = @as(f64, @floatFromInt(MAX_SIDE)) / @as(f64, @floatFromInt(@max(w, h)));
    const small_w = scaled(w, factor);
    const small_h = scaled(h, factor);
    const small_size = @as(usize, @intCast(small_w)) * @as(usize, @intCast(small_h)) * RGBA_BYTES;
    const small = try arena.alloc(u8, small_size);
    const layout = stb.STBIR_RGBA;
    const resized =
        stb.stbir_resize_uint8_srgb(pixels, w, h, 0, small.ptr, small_w, small_h, 0, layout);
    if (resized == null) return null;
    var output: Output = .{ .arena = arena };
    const stride = small_w * RGBA_BYTES;
    const written =
        stb.stbi_write_png_to_func(put, &output, small_w, small_h, RGBA_BYTES, small.ptr, stride);
    if (output.out_of_memory) return error.OutOfMemory;
    if (written == 0 or output.bytes.items.len >= data.len) return null;
    return output.bytes.items;
}

/// A side times `factor`, rounded to the nearest pixel, at least 1.
fn scaled(side: c_int, factor: f64) c_int {
    const value: c_int = @intFromFloat(@as(f64, @floatFromInt(side)) * factor + 0.5);
    return @max(value, 1);
}
