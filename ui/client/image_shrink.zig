//! Decodes and scales images with the vendored stb routines: the smaller copy that goes in a
//! prompt, and the thumbnail that a terminal draws.
const std = @import("std");
const prompt_image = @import("ymir_client").prompt_image;
const stb = @import("stb_png");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Mime = prompt_image.Mime;

/// Images over this byte size or long edge shrink on insert so several screenshots fit together.
pub const SHRINK_TARGET_BYTES: u32 = 512 * 1024;
pub const SHRINK_MAX_SIDE: c_int = 1568;
const SHRINK_FALLBACK_SIDES = [_]c_int{ 1280, 1024 };
/// Maximum decoded pixel count (64 MP -> 256 MiB RGBA) enforced across all resolution modes.
pub const DECODE_PIXELS_MAX: u64 = 64 * 1024 * 1024;
pub const DECODE_BYTES_MAX: u64 = DECODE_PIXELS_MAX * RGBA_BYTES;
pub const RGBA_BYTES: c_int = 4;
pub const RGB_BYTES: c_int = 3;
const JPEG_QUALITY_HIGH: c_int = 85;
const JPEG_QUALITY_LOW: c_int = 72;
const JPEG_QUALITY_FALLBACK: c_int = 75;
const EXIF_SEGMENTS_MAX: usize = 64;
const EXIF_FILL_MAX: usize = 64;
const EXIF_ENTRIES_MAX: usize = 256;

pub const DecodeCapStatus = enum(u8) {
    ok,
    exceeds_memory_cap,
    unprobed,
};

/// Header-only probe enforcing the safe decoded pixel/memory cap without allocating pixels.
pub fn check_decode_caps(data: []const u8) DecodeCapStatus {
    if (data.len == 0 or data.len > std.math.maxInt(c_int)) return .unprobed;
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    if (stb.stbi_info_from_memory(data.ptr, @intCast(data.len), &w, &h, &comp) == 0) {
        return .unprobed;
    }
    if (w <= 0 or h <= 0) return .unprobed;
    const pixel_count = std.math.mul(u64, @intCast(w), @intCast(h)) catch
        return .exceeds_memory_cap;
    const rgba_bytes = std.math.mul(u64, pixel_count, @as(u64, RGBA_BYTES)) catch
        return .exceeds_memory_cap;
    if (pixel_count > DECODE_PIXELS_MAX or rgba_bytes > DECODE_BYTES_MAX) {
        return .exceeds_memory_cap;
    }
    return .ok;
}

pub const ShrinkResult = union(enum) {
    keep,
    shrunk: struct { bytes: []u8, mime: Mime },
    too_much,
};

const EncodeOutput = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    out_of_memory: bool = false,
};

fn stb_write_cb(context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    const output: *EncodeOutput = @ptrCast(@alignCast(context.?));
    if (output.out_of_memory or size <= 0) return;
    const bytes: [*]const u8 = @ptrCast(data.?);
    output.bytes.appendSlice(output.arena, bytes[0..@intCast(size)]) catch |err| switch (err) {
        error.OutOfMemory => output.out_of_memory = true,
    };
}

/// Shrinks oversized PNG or unrotated JPEG images to fit `remaining_budget` (targeting
/// `SHRINK_TARGET_BYTES` so multiple Retina screenshots fit in one prompt). Small images
/// (`<= SHRINK_TARGET_BYTES`, `<= remaining_budget`, and long edge `<= SHRINK_MAX_SIDE`) stay
/// byte-identical.
pub fn shrink_for_prompt(
    gpa: Allocator,
    data: []const u8,
    mime: Mime,
    remaining_budget: usize,
) Allocator.Error!ShrinkResult {
    switch (mime) {
        .png => {},
        .jpeg => if (jpeg_has_exif_transform(data)) return .keep,
        .gif, .webp => return .keep,
    }
    if (data.len > std.math.maxInt(c_int)) return .keep;
    const length: c_int = @intCast(data.len);
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    if (stb.stbi_info_from_memory(data.ptr, length, &w, &h, &comp) == 0) return .keep;
    if (w <= 0 or h <= 0) return .keep;
    const long_edge = @max(w, h);
    const over_size = data.len > SHRINK_TARGET_BYTES or data.len > remaining_budget;
    if (!over_size and long_edge <= SHRINK_MAX_SIDE) return .keep;
    const pixel_count = @as(u64, @intCast(w)) * @as(u64, @intCast(h));
    if (pixel_count > DECODE_PIXELS_MAX) return .keep;

    const pixels = stb.stbi_load_from_memory(data.ptr, length, &w, &h, &comp, RGBA_BYTES);
    if (pixels == null) return .keep;
    defer stb.stbi_image_free(pixels);
    if (w <= 0 or h <= 0) return .keep;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const target = @min(@as(usize, SHRINK_TARGET_BYTES), remaining_budget);
    const base_dims = scaled_dims(w, h, SHRINK_MAX_SIDE);
    const orig_len = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * RGBA_BYTES;
    const base_rgba: []const u8 = if (base_dims.w == w and base_dims.h == h)
        pixels[0..orig_len]
    else
        (try resize_rgba(arena, pixels, w, h, base_dims.w, base_dims.h)) orelse return .keep;

    var best_bytes: []const u8 = &.{};
    var best_mime: Mime = mime;

    // 1. PNG at primary dimensions (<= 1568 px) preserves crisp UI text when it fits.
    if (mime == .png) {
        if (try encode_png(arena, base_rgba, base_dims.w, base_dims.h)) |png_bytes| {
            consider_candidate(&best_bytes, &best_mime, png_bytes, .png);
            if (best_bytes.len <= target) {
                return finish_shrink(gpa, data, remaining_budget, target, best_bytes, best_mime);
            }
        }
    }

    // 2. JPEG quality 85 -> 72 at primary dimensions (alpha composited over white).
    const base_rgb = try composite_rgb_over_white(arena, base_rgba, base_dims.w, base_dims.h);
    for ([_]c_int{ JPEG_QUALITY_HIGH, JPEG_QUALITY_LOW }) |quality| {
        if (try encode_jpeg(arena, base_rgb, base_dims.w, base_dims.h, quality)) |jpg_bytes| {
            consider_candidate(&best_bytes, &best_mime, jpg_bytes, .jpeg);
            if (best_bytes.len <= target) {
                return finish_shrink(gpa, data, remaining_budget, target, best_bytes, best_mime);
            }
        }
    }

    // 3. Downscale further (1280 -> 1024 px, JPEG quality 75) if still above target.
    for (SHRINK_FALLBACK_SIDES) |max_side| {
        if (@max(w, h) <= max_side) continue;
        const dims = scaled_dims(w, h, max_side);
        const fb_rgba = (try resize_rgba(arena, pixels, w, h, dims.w, dims.h)) orelse continue;
        const fb_rgb = try composite_rgb_over_white(arena, fb_rgba, dims.w, dims.h);
        if (try encode_jpeg(arena, fb_rgb, dims.w, dims.h, JPEG_QUALITY_FALLBACK)) |jpg_bytes| {
            consider_candidate(&best_bytes, &best_mime, jpg_bytes, .jpeg);
            if (best_bytes.len <= target) {
                return finish_shrink(gpa, data, remaining_budget, target, best_bytes, best_mime);
            }
        }
    }

    return finish_shrink(gpa, data, remaining_budget, target, best_bytes, best_mime);
}

/// An image as the prompt carries it; `bytes` belongs to the caller.
pub const Fitted = struct { bytes: []u8, mime: Mime };

/// The image for a prompt that has `budget` bytes left: `data` as it is, or a smaller copy.
pub fn fit_prompt(gpa: Allocator, data: []const u8, budget: usize) prompt_image.Error!Fitted {
    assert(budget <= prompt_image.PROMPT_BYTES_MAX);
    const mime = Mime.sniff(data) orelse return error.NotImage;
    if (data.len > prompt_image.READ_BYTES_MAX) return error.TooLarge;
    if (budget == 0) return error.TooMuch;
    if (check_decode_caps(data) == .exceeds_memory_cap) return error.TooLarge;
    switch (try shrink_for_prompt(gpa, data, mime, budget)) {
        .shrunk => |small| return .{ .bytes = small.bytes, .mime = small.mime },
        .too_much => return error.TooMuch,
        .keep => {},
    }
    if (data.len > prompt_image.PROMPT_BYTES_MAX) return error.TooLarge;
    if (data.len > budget) return error.TooMuch;
    return .{ .bytes = try gpa.dupe(u8, data), .mime = mime };
}

/// A PNG of `data` with no side over `side_max`; null: stb cannot decode the image (WebP).
pub fn thumbnail(gpa: Allocator, data: []const u8, side_max: u16) Allocator.Error!?[]u8 {
    assert(side_max > 0);
    if (check_decode_caps(data) != .ok) return null;
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    const length: c_int = @intCast(data.len);
    const pixels = stb.stbi_load_from_memory(data.ptr, length, &w, &h, &comp, RGBA_BYTES);
    if (pixels == null) return null;
    defer stb.stbi_image_free(pixels);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const dims = scaled_dims(w, h, side_max);
    const count = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * RGBA_BYTES;
    const small: []const u8 = if (dims.w == w and dims.h == h)
        pixels[0..count]
    else
        (try resize_rgba(arena, pixels, w, h, dims.w, dims.h)) orelse return null;
    const png = (try encode_png(arena, small, dims.w, dims.h)) orelse return null;
    return try gpa.dupe(u8, png);
}

fn consider_candidate(
    best_bytes: *[]const u8,
    best_mime: *Mime,
    candidate: []const u8,
    candidate_mime: Mime,
) void {
    if (candidate.len == 0) return;
    if (best_bytes.len == 0 or candidate.len < best_bytes.len) {
        best_bytes.* = candidate;
        best_mime.* = candidate_mime;
    }
}

fn finish_shrink(
    gpa: Allocator,
    original: []const u8,
    remaining_budget: usize,
    target: usize,
    best_bytes: []const u8,
    best_mime: Mime,
) Allocator.Error!ShrinkResult {
    if (best_bytes.len == 0 or best_bytes.len > prompt_image.PROMPT_BYTES_MAX) return .keep;
    if (best_bytes.len > remaining_budget) return .too_much;
    if (original.len <= target and best_bytes.len >= original.len) return .keep;
    if (original.len <= remaining_budget and best_bytes.len >= original.len) return .keep;
    return .{ .shrunk = .{
        .bytes = try gpa.dupe(u8, best_bytes),
        .mime = best_mime,
    } };
}

fn scaled_dims(w: c_int, h: c_int, max_side: c_int) struct { w: c_int, h: c_int } {
    const long_edge = @max(w, h);
    if (long_edge <= max_side) return .{ .w = w, .h = h };
    const factor = @as(f64, @floatFromInt(max_side)) / @as(f64, @floatFromInt(long_edge));
    return .{ .w = scaled_side(w, factor), .h = scaled_side(h, factor) };
}

fn scaled_side(side: c_int, factor: f64) c_int {
    const value: c_int = @intFromFloat(@as(f64, @floatFromInt(side)) * factor + 0.5);
    return @max(value, 1);
}

fn resize_rgba(
    arena: Allocator,
    src: [*]const u8,
    src_w: c_int,
    src_h: c_int,
    dst_w: c_int,
    dst_h: c_int,
) Allocator.Error!?[]u8 {
    const dst_len = @as(usize, @intCast(dst_w)) * @as(usize, @intCast(dst_h)) * RGBA_BYTES;
    const dst = try arena.alloc(u8, dst_len);
    const resized = stb.stbir_resize_uint8_srgb(
        src,
        src_w,
        src_h,
        0,
        dst.ptr,
        dst_w,
        dst_h,
        0,
        stb.STBIR_RGBA,
    );
    if (resized == null) return null;
    return dst;
}

fn composite_rgb_over_white(
    arena: Allocator,
    rgba: []const u8,
    w: c_int,
    h: c_int,
) Allocator.Error![]u8 {
    const count = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    const rgb = try arena.alloc(u8, count * RGB_BYTES);
    for (0..count) |i| {
        const src = rgba[i * 4 ..][0..4];
        const dst = rgb[i * 3 ..][0..3];
        const a: u16 = src[3];
        if (a == 255) {
            dst[0] = src[0];
            dst[1] = src[1];
            dst[2] = src[2];
        } else {
            const bg: u16 = 255 * (255 - a);
            dst[0] = @intCast((@as(u16, src[0]) * a + bg + 127) / 255);
            dst[1] = @intCast((@as(u16, src[1]) * a + bg + 127) / 255);
            dst[2] = @intCast((@as(u16, src[2]) * a + bg + 127) / 255);
        }
    }
    return rgb;
}

pub fn encode_png(
    arena: Allocator,
    rgba: []const u8,
    w: c_int,
    h: c_int,
) Allocator.Error!?[]const u8 {
    var output: EncodeOutput = .{ .arena = arena };
    const written = stb.stbi_write_png_to_func(
        stb_write_cb,
        &output,
        w,
        h,
        RGBA_BYTES,
        rgba.ptr,
        w * RGBA_BYTES,
    );
    if (output.out_of_memory) return error.OutOfMemory;
    if (written == 0 or output.bytes.items.len == 0) return null;
    return output.bytes.items;
}

pub fn encode_jpeg(
    arena: Allocator,
    rgb: []const u8,
    w: c_int,
    h: c_int,
    quality: c_int,
) Allocator.Error!?[]const u8 {
    var output: EncodeOutput = .{ .arena = arena };
    const written = stb.stbi_write_jpg_to_func(
        stb_write_cb,
        &output,
        w,
        h,
        RGB_BYTES,
        rgb.ptr,
        quality,
    );
    if (output.out_of_memory) return error.OutOfMemory;
    if (written == 0 or output.bytes.items.len == 0) return null;
    return output.bytes.items;
}

/// Returns true when a JPEG carries an EXIF Orientation tag other than 1 (normal), so we avoid
/// re-encoding and stripping orientation metadata from rotated camera photos.
pub fn jpeg_has_exif_transform(data: []const u8) bool {
    if (data.len < 4 or data[0] != 0xff or data[1] != 0xd8) return false;
    var pos: usize = 2;
    for (0..EXIF_SEGMENTS_MAX) |_| {
        if (pos >= data.len or data[pos] != 0xff) return false;
        for (0..EXIF_FILL_MAX) |_| {
            if (pos >= data.len or data[pos] != 0xff) break;
            pos += 1;
        }
        if (pos >= data.len or data[pos] == 0xff) return false;
        const marker = data[pos];
        pos += 1;
        if (marker == 0xda or marker == 0xd9 or marker == 0x00) return false;
        if ((marker >= 0xd0 and marker <= 0xd8) or marker == 0x01) continue;
        if (data.len - pos < 2) return false;
        const seg_len: usize = std.mem.readInt(u16, data[pos..][0..2], .big);
        if (seg_len < 2 or seg_len > data.len - pos) return false;
        const body = data[pos + 2 .. pos + seg_len];
        if (marker == 0xe1 and std.mem.startsWith(u8, body, "Exif\x00\x00")) {
            if (exif_orientation_rotated(body[6..])) return true;
        }
        pos += seg_len;
    }
    return false;
}

fn exif_orientation_rotated(tiff: []const u8) bool {
    if (tiff.len < 8) return false;
    const endian: std.lang.Endian = if (tiff[0] == 'I' and tiff[1] == 'I')
        .little
    else if (tiff[0] == 'M' and tiff[1] == 'M')
        .big
    else
        return false;
    if (std.mem.readInt(u16, tiff[2..4], endian) != 42) return false;
    const ifd_offset: usize = std.mem.readInt(u32, tiff[4..8], endian);
    if (ifd_offset > tiff.len or tiff.len - ifd_offset < 2) return false;
    const raw_count: usize = std.mem.readInt(u16, tiff[ifd_offset..][0..2], endian);
    const count = @min(raw_count, EXIF_ENTRIES_MAX);
    const table_start = ifd_offset + 2;
    for (0..count) |i| {
        const off = table_start + i * 12;
        if (off > tiff.len or tiff.len - off < 12) break;
        const tag = std.mem.readInt(u16, tiff[off..][0..2], endian);
        if (tag == 0x0112) {
            const orient = std.mem.readInt(u16, tiff[off + 8 ..][0..2], endian);
            return orient != 1;
        }
    }
    return false;
}
