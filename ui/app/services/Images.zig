//! Bounded storage for image chips shared by the editor, its undo steps and queued drafts.
const Images = @This();
const std = @import("std");
const titan = @import("titan");
const wire = @import("ymir_client").wire;
const stb = @import("stb_png");
const mention = @import("../pages/chat/composer/mention.zig");
const markdown = titan.markdown;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const elements = titan.elements;
const div = elements.div;

entries: std.MultiArrayList(Entry) = .empty,
bytes: std.ArrayList(u8) = .empty,
pasted: u32 = 0,
full_resolution: bool = false,

pub const empty: Images = .{};
pub const COUNT_MAX = 8;
/// Allow base64 expansion and leave room for the prompt and the JSON envelope.
pub const PROMPT_BYTES_MAX = 2 * 1024 * 1024;
/// Maximum file size probed on attach (reference: `src/attach/attach.odin:14`, 8 * 5 MiB).
pub const READ_BYTES_MAX: u32 = 40 * 1024 * 1024;
/// Images over this byte size or long edge shrink on insert so several screenshots fit together.
const SHRINK_TARGET_BYTES: u32 = 512 * 1024;
const SHRINK_MAX_SIDE: c_int = 1568;
const SHRINK_FALLBACK_SIDES = [_]c_int{ 1280, 1024 };
/// Maximum decoded pixel count (64 MP -> 256 MiB RGBA) enforced across all resolution modes.
pub const DECODE_PIXELS_MAX: u64 = 64 * 1024 * 1024;
pub const DECODE_BYTES_MAX: u64 = DECODE_PIXELS_MAX * RGBA_BYTES;
const RGBA_BYTES: c_int = 4;
const RGB_BYTES: c_int = 3;
const JPEG_QUALITY_HIGH: c_int = 85;
const JPEG_QUALITY_LOW: c_int = 72;
const JPEG_QUALITY_FALLBACK: c_int = 75;
const EXIF_SEGMENTS_MAX: usize = 64;
const EXIF_FILL_MAX: usize = 64;
const EXIF_ENTRIES_MAX: usize = 256;
const STORAGE_BYTES_MAX = 64 * 1024 * 1024;
pub const STORAGE_COUNT_MAX = 512;
const PATH_BYTES_MAX = 4096;
const SELECTOR = "\u{fe00}";
const ID_BYTES = 3 * SELECTOR.len;
pub const ImageId = enum(u16) { _ };
const Entry = struct { start: u32, len: u32, mime: Mime, hash: u64 = 0 };

pub const Attachment = struct {
    id: ImageId,
    name_buf: [mention.LABEL_BYTES_MAX - ID_BYTES]u8 = undefined,
    name_len: u8 = 0,

    pub fn name(att: *const Attachment) []const u8 {
        return att.name_buf[0..att.name_len];
    }

    pub fn init(id: ImageId, label: []const u8) Attachment {
        var result: Attachment = .{ .id = id };
        const kept = markdown.clip_utf8(label, result.name_buf.len);
        @memcpy(result.name_buf[0..kept.len], kept);
        result.name_len = @intCast(kept.len);
        return result;
    }
};

pub const AttachmentList = struct {
    items: [COUNT_MAX]Attachment = undefined,
    count: u8 = 0,

    pub const empty: AttachmentList = .{};

    pub fn slice(list: *const AttachmentList) []const Attachment {
        return list.items[0..list.count];
    }

    pub fn append(list: *AttachmentList, item: Attachment) void {
        if (list.count >= COUNT_MAX) return;
        list.items[list.count] = item;
        list.count += 1;
    }

    pub fn append_slice(list: *AttachmentList, extra: []const Attachment) void {
        for (extra) |item| list.append(item);
    }
};

comptime {
    assert(STORAGE_COUNT_MAX <= 1 << 12);
    assert(STORAGE_BYTES_MAX <= std.math.maxInt(u32));
    const base64_bytes = std.base64.standard.Encoder.calcSize(PROMPT_BYTES_MAX);
    assert(base64_bytes + 64 * 1024 < wire.MESSAGE_BYTES_MAX);
}

const Mime = enum {
    png,
    jpeg,
    gif,
    webp,

    fn sniff(data: []const u8) ?Mime {
        if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return .png;
        if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return .jpeg;
        if (std.mem.startsWith(u8, data, "GIF8")) return .gif;
        if (data.len >= 12) {
            if (std.mem.startsWith(u8, data, "RIFF")) {
                if (std.mem.eql(u8, data[8..12], "WEBP")) return .webp;
            }
        }
        return null;
    }

    fn name(mime: Mime) []const u8 {
        return switch (mime) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }
};

pub const Error = Allocator.Error || error{
    NotImage,
    TooLarge,
    TooMany,
    TooMuch,
    StorageFull,
    NoRoom,
    Unreadable,
};

pub const ResolutionMode = enum(u8) {
    downscale,
    full_resolution,
};

pub const DecodeCapStatus = enum(u8) {
    ok,
    exceeds_memory_cap,
    unprobed,
};

pub fn resolution_mode(images: *const Images) ResolutionMode {
    return if (images.full_resolution) .full_resolution else .downscale;
}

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

pub fn deinit(images: *Images, gpa: Allocator) void {
    images.entries.deinit(gpa);
    images.bytes.deinit(gpa);
    images.* = undefined;
}
pub fn path_is_image(path: []const u8) bool {
    const ext = std.fs.path.extension(std.fs.path.basenameWindows(path));
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(ext, candidate)) return true;
    }
    return false;
}

/// The opened file must be regular. Nonblocking open on POSIX also closes the stat/open race
/// if a regular file is replaced with a FIFO.
fn open_file(io: std.Io, path: [:0]const u8) error{Unreadable}!std.Io.File {
    if (@import("builtin").os.tag == .windows) {
        return std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false }) catch
            return error.Unreadable;
    }
    const flags: std.c.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true };
    const fd = std.c.open(path.ptr, flags);
    if (fd < 0) return error.Unreadable;
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

pub fn open_regular_file(io: std.Io, path: []const u8) error{Unreadable}!std.Io.File {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return error.Unreadable;
    if (std.mem.findScalar(u8, path, 0) != null) return error.Unreadable;
    var terminated: [PATH_BYTES_MAX + 1]u8 = undefined;
    @memcpy(terminated[0..path.len], path);
    terminated[path.len] = 0;
    return open_file(io, terminated[0..path.len :0]);
}

pub fn read_file(io: std.Io, gpa: Allocator, path: []const u8) Error![]u8 {
    const file = try open_regular_file(io, path);
    defer file.close(io);
    const stat = file.stat(io) catch return error.Unreadable;
    if (stat.kind != .file or stat.size == 0) return error.Unreadable;
    if (stat.size > READ_BYTES_MAX) return error.TooLarge;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const data = reader.interface.allocRemaining(gpa, .limited(READ_BYTES_MAX + 1)) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.Unreadable,
            error.StreamTooLong => error.TooLarge,
        };
    if (data.len == 0) {
        gpa.free(data);
        return error.Unreadable;
    }
    if (data.len > READ_BYTES_MAX) {
        gpa.free(data);
        return error.TooLarge;
    }
    return data;
}

const Chip = struct {
    source: ?[]const u8,
    data: []const u8,
    text: []const u8,
    caret: u32,
    ctx: ?*const titan.Context = null,
    width: f32 = 0,
};

/// `source` is the basename for a file, or null for an image pasted from the clipboard.
/// The returned text is one atomic chip and its separating spaces.
pub fn insert(
    images: *Images,
    gpa: Allocator,
    scratch: []u8,
    chip: Chip,
) Error![]const u8 {
    assert(chip.caret <= chip.text.len);
    if (chip.data.len == 0) return error.Unreadable;
    const sniffed_mime = Mime.sniff(chip.data) orelse return error.NotImage;
    const active = images.scan(chip.text) catch |err| return err;
    if (active.count == COUNT_MAX) return error.TooMany;
    if (chip.data.len > READ_BYTES_MAX) return error.TooLarge;
    if (images.entries.len == STORAGE_COUNT_MAX) return error.StorageFull;
    const remaining_budget: usize = PROMPT_BYTES_MAX - active.bytes;
    if (remaining_budget == 0) {
        return if (chip.data.len > PROMPT_BYTES_MAX) error.TooLarge else error.TooMuch;
    }
    switch (check_decode_caps(chip.data)) {
        .exceeds_memory_cap => return error.TooLarge,
        .ok, .unprobed => {},
    }
    var shrunk_bytes: ?[]u8 = null;
    defer if (shrunk_bytes) |buf| gpa.free(buf);
    var stored_data: []const u8 = chip.data;
    var mime: Mime = sniffed_mime;
    switch (images.resolution_mode()) {
        .downscale => switch (try shrink_for_prompt(
            gpa,
            chip.data,
            sniffed_mime,
            remaining_budget,
        )) {
            .keep => {},
            .shrunk => |s| {
                shrunk_bytes = s.bytes;
                stored_data = s.bytes;
                mime = s.mime;
            },
            .too_much => return error.TooMuch,
        },
        .full_resolution => {},
    }
    if (stored_data.len > PROMPT_BYTES_MAX) return error.TooLarge;
    if (stored_data.len > remaining_budget) return error.TooMuch;
    if (stored_data.len > STORAGE_BYTES_MAX - images.bytes.items.len) return error.StorageFull;
    var name_buffer: [mention.LABEL_BYTES_MAX - ID_BYTES]u8 = undefined;
    const filename = if (chip.source) |source|
        sanitize(&name_buffer, source)
    else
        std.mem.print(&name_buffer, "pasted-{d}.{t}", .{ images.pasted + 1, mime }) catch
            unreachable; // The count never exceeds STORAGE_COUNT_MAX.
    var short: [name_buffer.len]u8 = undefined;
    const name = if (chip.ctx) |ctx| fit_name(ctx, filename, chip.width, &short) else filename;
    const id: ImageId = @fromBackingInt(@as(u16, @intCast(images.entries.len)));
    const lead = chip.caret > 0 and !std.ascii.isWhitespace(chip.text[chip.caret - 1]);
    const value = chip_text(scratch, .{ .lead = lead, .name = name, .id = id }) orelse
        return error.NoRoom;
    try images.entries.ensureUnusedCapacity(gpa, 1);
    try images.bytes.ensureUnusedCapacity(gpa, stored_data.len);
    errdefer comptime unreachable;
    images.entries.appendAssumeCapacity(.{
        .start = @intCast(images.bytes.items.len),
        .len = @intCast(stored_data.len),
        .mime = mime,
    });
    images.bytes.appendSliceAssumeCapacity(stored_data);
    if (chip.source == null) images.pasted += 1;
    return value;
}

const ShrinkResult = union(enum) {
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
fn shrink_for_prompt(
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
    if (best_bytes.len == 0 or best_bytes.len > PROMPT_BYTES_MAX) return .keep;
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

fn encode_png(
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

fn encode_jpeg(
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
fn jpeg_has_exif_transform(data: []const u8) bool {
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

fn sanitize(buffer: []u8, name: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(name)) return "Image";
    const kept = markdown.clip_utf8(name, buffer.len);
    for (kept, buffer[0..kept.len]) |byte, *out| {
        out.* = if (std.ascii.isControl(byte)) '_' else byte;
    }
    if (std.mem.find(u8, kept, mention.TOK_END) != null) return "Image";
    return if (kept.len == 0) "Image" else buffer[0..kept.len];
}

const CHIP_WIDTH_MAX: f32 = 240;

fn fit_name(ctx: *const titan.Context, name: []const u8, width: f32, out: []u8) []const u8 {
    if (ctx.metrics.unit != .pixel) return name;
    const scale = ctx.metrics.line / 20;
    const padding = ctx.text_size(.ui, mention.TOK_PAD ++ mention.TOK_END).width;
    const available = @min(width, CHIP_WIDTH_MAX * scale) - padding;
    if (ctx.text_size(.ui, name).width <= available) return name;
    const ellipsis = "…";
    var end = @min(name.len, out.len - ellipsis.len);
    for (0..name.len) |_| {
        const prefix = markdown.clip_utf8(name, end);
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len..][0..ellipsis.len], ellipsis);
        const short = out[0 .. prefix.len + ellipsis.len];
        if (prefix.len == 0 or ctx.text_size(.ui, short).width <= available) return short;
        end = prefix.len - 1;
    }
    return ellipsis;
}

const Label = struct { lead: bool, name: []const u8, id: ImageId };

fn chip_text(scratch: []u8, label: Label) ?[]const u8 {
    // Variation selectors have zero advance. They let two files with the same name keep
    // distinct IDs in a text edit without changing the displayed filename.
    var id_bytes: [ID_BYTES]u8 = undefined;
    for (0..3) |index| {
        const at = index * SELECTOR.len;
        @memcpy(id_bytes[at..][0..SELECTOR.len], SELECTOR);
        const shift: u4 = @intCast(index * 4);
        id_bytes[at + 2] |= @as(u8, @truncate(@backingInt(label.id) >> shift)) & 15;
    }
    return std.mem.print(scratch, "{s}{s}{s}{s}{s} ", .{
        if (label.lead) " " else "", mention.TOK_PAD, label.name, &id_bytes, mention.TOK_END,
    }) catch null;
}

pub fn image_id(images: *const Images, token: []const u8) ?ImageId {
    assert(token.len >= mention.TOK_PAD.len + mention.TOK_END.len);
    const end = token.len - mention.TOK_END.len;
    if (end < mention.TOK_PAD.len + ID_BYTES) return null;
    const suffix = token[end - ID_BYTES .. end];
    var id: u16 = 0;
    for (0..3) |index| {
        const at = index * SELECTOR.len;
        if (!std.mem.startsWith(u8, suffix[at..], SELECTOR[0..2])) return null;
        const digit = suffix[at + 2] -% SELECTOR[2];
        if (digit > 15) return null;
        id |= @as(u16, digit) << @as(u4, @intCast(index * 4));
    }
    if (id >= images.entries.len) return null;
    return @fromBackingInt(id);
}

/// Read the displayed name after `image_id` validates the token.
pub fn chip_label(token: []const u8) []const u8 {
    assert(token.len > mention.TOK_PAD.len + mention.TOK_END.len + ID_BYTES);
    return token[mention.TOK_PAD.len .. token.len - mention.TOK_END.len - ID_BYTES];
}

/// The number of `image` in `text`, in first-use order of its unique images: the number of
/// its "[Image #n]" in the sent text (`numbered`). Null when `text` has no chip of it.
pub fn ordinal(images: *const Images, text: []const u8, image: ImageId) ?u16 {
    var seen: [COUNT_MAX]ImageId = undefined;
    var count: u16 = 0;
    var from: u32 = 0;
    for (0..text.len) |_| {
        const token = images.next_chip(text, from) orelse break;
        from = token.end;
        const id = images.image_id(text[token.start..token.end]) orelse continue;
        const index = std.mem.findScalar(ImageId, seen[0..count], id) orelse index: {
            if (count == COUNT_MAX) return null;
            seen[count] = id;
            count += 1;
            break :index count - 1;
        };
        if (id == image) return @intCast(index + 1);
    }
    return null;
}

pub const ChipLook = struct {
    pitch: f32,
    advance: f32,
    ink: titan.command.ColorToken,
    tag: []const u8 = "chip",
    remove: ?titan.Id = null,
    /// The glyph icon when `file_icon` is null (e.g. `.message_square` for quotes, `.file` for
    /// pasted text; reference: src/gui/app_tokens.odin:350-355).
    icon: titan.command.Icon = .file,
    /// The file-type badge in the chip's left room; null draws `icon`.
    file_icon: ?titan.command.FileIcon = .image,
    hovered: bool = false,
    pressed: bool = false,
    ring: bool = false,
};

pub const SentMarker = struct {
    start: u32,
    end: u32,
    number: u16,

    pub fn label(marker: SentMarker, buffer: *[9]u8) []const u8 {
        return std.mem.print(buffer, "Image {d}", .{marker.number}) catch unreachable;
    }
};

pub fn sent_marker(text: []const u8, from: u32) ?SentMarker {
    const prefix = "[Image #";
    var position = from;
    for (from..text.len) |_| {
        const found = std.mem.findPos(u8, text, position, prefix) orelse return null;
        const start: u32 = @intCast(found);
        position = start + @as(u32, prefix.len);
        var end = position;
        var number: u16 = 0;
        for (text[position..][0..@min(3, text.len - position)]) |byte| {
            if (!std.ascii.isDigit(byte)) break;
            number = number * 10 + (byte - '0');
            end += 1;
        }
        if (number > 0 and end < text.len and text[end] == ']') {
            return .{ .start = start, .end = end + 1, .number = number };
        }
    }
    return null;
}

pub fn sent_advance(measure: titan.context.MeasureText, density: f32, name: []const u8) f32 {
    // Use the same token measure as the composer, without the space after the chip.
    var buffer: [mention.TOK_PAD.len + 9 + ID_BYTES + mention.TOK_END.len + 1]u8 = undefined;
    const token = chip_text(&buffer, .{ .lead = false, .name = name, .id = @fromBackingInt(0) });
    const bytes = token orelse unreachable;
    const width = measure.function(measure.renderer, .ui, bytes[0 .. bytes.len - 1]).width;
    return if (density > 0) @ceil(width * density - 0.01) / density else width;
}

/// The chip uses the line pitch with a one-point inset at each end. Center its ink
/// in that slot without the leading of a regular label.
pub fn draw_chip(
    ctx: *titan.Context,
    id: titan.Id,
    name: []const u8,
    look: ChipLook,
) titan.context.Error!void {
    assert(ctx.metrics.unit == .pixel);
    assert(look.advance > 0);
    const scale = ctx.metrics.line / 20;
    const inset = @min(2 * scale, look.advance);
    const width = look.advance - inset;
    const height = look.pitch;
    const lead = ctx.text_size(.ui, mention.TOK_PAD).width;
    const options: titan.element.BoxOptions = .{
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
        .fill = .accent,
        .radius = .inner,
        .border = .thin,
        .border_color = .accent,
        .overlay_border = true,
        .align_y = .center,
        .clip_x = true,
    };
    var border = ctx.options.theme.rgba(.accent);
    border.a = 90;
    const fill_alpha: u8 = if (look.pressed) 100 else if (look.hovered) 70 else 40;
    var tree = elements.open(ctx);
    defer tree.close();
    try ctx.open(id, titan.element.box_declaration(ctx, options), .{
        .tag = try ctx.add_tag(id, look.tag),
        .color = .accent,
        .border_color = if (look.ring) .focus else .accent,
        .border_override = if (look.ring) null else border,
        .border = if (look.ring) .focus else .thin,
        .radius = .inner,
        .fill_alpha_max = fill_alpha,
        .paint_inset_y = scale,
    });
    const lead_box = try tree.begin(ctx, div().at(@src()).w(.{ .fixed = lead })
        .h(.{ .fixed = height }).justify_center().items_center());
    if (look.remove == null) _ = try titan.label(ctx, @src(), look.icon.glyph(), .{
        .icon = look.icon,
        .file_icon = look.file_icon,
        .icon_size = titan.Tag.ICON_SIZE,
        .color = .accent_text,
        .wrap = .none,
    });
    lead_box.end(ctx);
    _ = try titan.label(ctx, @src(), name, .{
        .type_style = .editor,
        .color = look.ink,
        .wrap = .none,
    });
    if (look.remove) |remove| {
        // Replace the file icon while the pointer is over the chip. The advance stays fixed.
        var overlay = titan.element.box_declaration(ctx, .{
            .width = .{ .fixed = lead },
            .height = .{ .fixed = height },
            .align_x = .center,
            .align_y = .center,
        });
        overlay.floating = .{ .attach_to = .parent };
        try ctx.open(remove, overlay, .{
            .tag = try ctx.add_tag(remove, "remove_image"),
            .semantic = .button,
        });
        _ = try titan.label(ctx, @src(), titan.command.Icon.close.glyph(), .{
            .icon = .close,
            .icon_size = titan.Tag.ICON_SIZE,
            .color = .accent_text,
            .wrap = .none,
        });
        ctx.close();
    }
    ctx.close();
    try tree.lower(ctx, div().key(@backingInt(id)).w(.{ .fixed = inset }));
}

/// The first chip of a stored image in `text` that starts at or after `from`. A broken chip or
/// a chip of another kind before it does not hide it.
pub fn next_chip(images: *const Images, text: []const u8, from: u32) ?titan.text_edit.Range {
    if (images.entries.len == 0) return null;
    var at = from;
    // Each pass moves `at` past the first no-break space of a pad.
    for (0..text.len + 1) |_| {
        if (at >= text.len) return null;
        const start: u32 = @intCast(std.mem.findPos(u8, text, at, mention.TOK_PAD) orelse
            return null);
        const chip = mention.chip_next(text, start) orelse return null;
        if (chip.start == start and images.image_id(text[chip.start..chip.end]) != null) {
            return chip;
        }
        at = start + @as(u32, "\u{a0}".len);
    }
    return null;
}

/// A recalled or edited draft can have stored images whose chips are no longer in the text.
pub fn has_chip(images: *const Images, text: []const u8) bool {
    if (images.entries.len == 0) return false;
    var from: u32 = 0;
    for (0..text.len) |_| {
        const token = images.next_chip(text, from) orelse break;
        if (images.image_id(text[token.start..token.end]) != null) return true;
        from = token.end;
    }
    return false;
}

const Scan = struct {
    bytes: u32 = 0,
    count: u8 = 0,
    ids: [COUNT_MAX]ImageId = undefined,
    names: [COUNT_MAX][]const u8 = undefined,

    fn index_of(scan_result: *const Scan, id: ImageId) ?usize {
        return std.mem.findScalar(ImageId, scan_result.ids[0..scan_result.count], id);
    }
};
const ScanError = error{ TooMany, TooLarge };

fn scan(images: *const Images, text: []const u8) ScanError!Scan {
    var result: Scan = .{};
    var from: u32 = 0;
    for (0..text.len) |_| {
        const token = images.next_chip(text, from) orelse break;
        from = token.end;
        const id = images.image_id(text[token.start..token.end]) orelse continue;
        if (result.index_of(id) != null) continue;
        if (result.count == COUNT_MAX) return error.TooMany;
        const len = images.entries.items(.len)[@backingInt(id)];
        if (len > PROMPT_BYTES_MAX - result.bytes) return error.TooLarge;
        result.ids[result.count] = id;
        result.names[result.count] = text[token.start + mention.TOK_PAD.len .. token.end - mention.TOK_END.len - ID_BYTES];
        result.count += 1;
        result.bytes += len;
    }
    return result;
}

pub const PayloadError = ScanError || Allocator.Error;

/// Replace the chips with numbered text and encode images in the order of the chips.
pub fn payload(images: *const Images, arena: Allocator, text: []const u8) PayloadError!wire.Input {
    if (images.entries.len == 0) return .{ .text = text };
    const scanned = try images.scan(text);
    if (scanned.count == 0) return .{ .text = text };
    const attached = try arena.alloc(wire.Image, scanned.count);
    const encoder = std.base64.standard.Encoder;
    for (scanned.ids[0..scanned.count], attached) |id, *image| {
        const row = images.entries.get(@backingInt(id));
        const output = try arena.alloc(u8, encoder.calcSize(row.len));
        image.* = .{
            .mime_type = row.mime.name(),
            .base64 = encoder.encode(output, images.content(id)),
        };
    }
    // The reference trims ASCII space, leaving the no-break spaces in the chip intact.
    const body = std.mem.trim(u8, text, " \t\r\n");
    return .{ .text = try images.numbered(arena, body, &scanned, null), .images = attached };
}

fn numbered(
    images: *const Images,
    arena: Allocator,
    body: []const u8,
    scanned: *const Scan,
    marks: ?[]u8,
) Allocator.Error![]const u8 {
    var prose: std.Io.Writer.Allocating = .init(arena);
    var from: u32 = 0;
    var copied: u32 = 0;
    for (0..body.len) |_| {
        const token = images.next_chip(body, from) orelse break;
        from = token.end;
        const id = images.image_id(body[token.start..token.end]) orelse continue;
        const index = scanned.index_of(id).?;
        prose.writer.writeAll(body[copied..token.start]) catch return error.OutOfMemory;
        if (marks) |bits| {
            const at = prose.written().len;
            bits[at / 8] |= @as(u8, 1) << @as(u3, @truncate(at));
        }
        prose.writer.print("[Image #{d}]", .{index + 1}) catch return error.OutOfMemory;
        copied = token.end;
    }
    prose.writer.writeAll(body[copied..]) catch return error.OutOfMemory;
    return prose.written();
}

pub const Named = struct { name: []const u8, data: []const u8 };
pub const SavedDraft = struct {
    text: []const u8,
    attachments: []const Named,
    /// One bit per byte. A set bit identifies an attachment, not a typed image label.
    marks: ?[]const u8 = null,
};

/// The database stores the numbered text and the original named blobs, not transient IDs.
pub fn pack_draft(
    images: *const Images,
    arena: Allocator,
    text: []const u8,
) PayloadError!?SavedDraft {
    const scanned = try images.scan(text);
    if (scanned.count == 0) return null;
    const attachments = try arena.alloc(Named, scanned.count);
    for (attachments, 0..) |*attachment, index| attachment.* = .{
        .name = scanned.names[index],
        .data = images.content(scanned.ids[index]),
    };
    comptime assert(mention.TOK_PAD.len + ID_BYTES + mention.TOK_END.len >= "[Image #8]".len);
    const marks = try arena.alloc(u8, @divCeil(text.len, 8));
    @memset(marks, 0);
    const numbered_text = try images.numbered(arena, text, &scanned, marks);
    return .{
        .text = numbered_text,
        .attachments = attachments,
        .marks = marks[0..@divCeil(numbered_text.len, 8)],
    };
}

pub fn unpack_draft(
    images: *Images,
    gpa: Allocator,
    arena: Allocator,
    saved: SavedDraft,
    text_bytes_max: u32,
) Error![]const u8 {
    if (saved.attachments.len > COUNT_MAX) return error.TooMany;
    if (saved.text.len > text_bytes_max) return error.NoRoom;
    if (saved.marks) |bits| {
        if (bits.len != @divCeil(saved.text.len, 8)) return error.Unreadable;
    }
    const entries_before = images.entries.len;
    const bytes_before = images.bytes.items.len;
    errdefer {
        images.entries.shrinkRetainingCapacity(entries_before);
        images.bytes.shrinkRetainingCapacity(bytes_before);
    }
    var buffer: [COUNT_MAX][mention.LABEL_BYTES_MAX + 16]u8 = undefined;
    var tokens: [COUNT_MAX][]const u8 = @splat("");
    var result: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    const prefix = "[Image #";
    const marker_len = prefix.len + 2;
    for (0..saved.text.len) |at| {
        if (at < copied or marker_len > saved.text.len - at) continue;
        if (saved.marks) |bits| {
            if ((bits[at / 8] >> @as(u3, @truncate(at))) & 1 == 0) continue;
        }
        const marker = saved.text[at..][0..marker_len];
        if (!std.mem.startsWith(u8, marker, prefix) or marker[marker_len - 1] != ']') continue;
        const index = marker[prefix.len] -% '1';
        if (index >= saved.attachments.len) continue;
        if (tokens[index].len == 0) {
            const attachment = saved.attachments[index];
            const chip = try images.insert(gpa, &buffer[index], .{
                .text = "",
                .caret = 0,
                .source = attachment.name,
                .data = attachment.data,
            });
            tokens[index] = chip[0 .. chip.len - 1];
        }
        if (result.items.len + at - copied + tokens[index].len > text_bytes_max)
            return error.NoRoom;
        try result.appendSlice(arena, saved.text[copied..at]);
        try result.appendSlice(arena, tokens[index]);
        copied = at + marker_len;
    }
    if (result.items.len + saved.text.len - copied > text_bytes_max) return error.NoRoom;
    try result.appendSlice(arena, saved.text[copied..]);
    return result.items;
}

pub const Draft = struct { text: []const u8, caret: u32 };

/// The saved draft format is text only. An image ID is not valid in another GUI process.
pub fn draft_text(images: *const Images, arena: Allocator, draft: Draft) Allocator.Error!Draft {
    var from: u32 = 0;
    var copied: u32 = 0;
    var removed: u32 = 0;
    var result: std.ArrayList(u8) = .empty;
    for (0..draft.text.len) |_| {
        const token = images.next_chip(draft.text, from) orelse break;
        from = token.end;
        if (images.image_id(draft.text[token.start..token.end]) == null) continue;
        try result.appendSlice(arena, draft.text[copied..token.start]);
        removed += @min(token.end, draft.caret) -| token.start;
        copied = token.end;
    }
    if (copied == 0) return draft;
    try result.appendSlice(arena, draft.text[copied..]);
    return .{ .text = result.items, .caret = draft.caret - removed };
}

pub fn content(images: *const Images, id: ImageId) []const u8 {
    const row = images.entries.get(@backingInt(id));
    return images.bytes.items[row.start..][0..row.len];
}

/// FNV-1a 64-bit hash of an attached image's bytes, computed once and cached on its entry.
/// reference: src/gui/app_images.odin:361 (`img_mem_src`)
pub fn content_hash(images: *Images, id: ImageId) u64 {
    const index = @backingInt(id);
    const hashes = images.entries.items(.hash);
    if (hashes[index] == 0) {
        hashes[index] = std.hash.Fnv1a_64.hash(images.content(id));
    }
    return hashes[index];
}

/// Gather unique images referenced by `text` in chip order.
/// reference: src/gui/app_attach.odin:55 (`take_chips`)
pub fn take_chips(images: *const Images, text: []const u8) ScanError!AttachmentList {
    const scanned = try images.scan(text);
    var list: AttachmentList = .empty;
    for (0..scanned.count) |idx| {
        list.append(.init(scanned.ids[idx], scanned.names[idx]));
    }
    return list;
}

/// Replace `[Image #k]` markers in `text` with atomic chip tokens for `list`.
/// reference: src/gui/app_attach.odin:142 (`restore_steered`)
pub fn restore_markers(
    images: *const Images,
    arena: Allocator,
    text: []const u8,
    list: *const AttachmentList,
) Allocator.Error![]const u8 {
    if (list.count == 0) return arena.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var copied: u32 = 0;
    var from: u32 = 0;
    for (0..text.len) |_| {
        const marker = sent_marker(text, from) orelse break;
        from = marker.end;
        if (marker.number == 0 or marker.number > list.count) continue;
        const att = &list.items[marker.number - 1];
        if (@backingInt(att.id) >= images.entries.len) continue;
        try out.appendSlice(arena, text[copied..marker.start]);
        var chip_buf: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
        const token = chip_text(&chip_buf, .{
            .lead = false,
            .name = att.name(),
            .id = att.id,
        }) orelse continue;
        // Strip the trailing space emitted by `chip_text` so surrounding spacing stays intact.
        try out.appendSlice(arena, token[0 .. token.len - 1]);
        copied = marker.end;
    }
    try out.appendSlice(arena, text[copied..]);
    return out.toOwnedSlice(arena);
}

/// A Finder paste contains the URL representation, not a display name or a POSIX path.
pub fn clipboard_file_path(buf: []u8, url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "file://")) return null;
    const path = parse_file_path(buf, url) orelse return null;
    if (std.mem.startsWith(u8, path, "//") or !std.unicode.utf8ValidateSlice(path)) return null;
    return path;
}

/// Parse a dropped or pasted local path (`file://` URI or absolute `/` path).
/// reference: src/attach/attach.odin:142 (`file_path`)
pub fn parse_file_path(buf: []u8, text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "file://")) {
        var rest = trimmed["file://".len..];
        if (std.mem.startsWith(u8, rest, "localhost/")) {
            rest = rest["localhost".len..];
        }
        if (!std.mem.startsWith(u8, rest, "/")) return null;
        var out_len: usize = 0;
        var i: usize = 0;
        while (i < rest.len) {
            if (out_len >= buf.len) return null;
            if (rest[i] == '%') {
                if (i + 2 >= rest.len) return null;
                const hi = hex_digit(rest[i + 1]) orelse return null;
                const lo = hex_digit(rest[i + 2]) orelse return null;
                const byte = (@as(u8, hi) << 4) | lo;
                if (byte == 0 or byte == '\n') return null;
                buf[out_len] = byte;
                out_len += 1;
                i += 3;
            } else {
                if (rest[i] == 0 or rest[i] == '\n') return null;
                buf[out_len] = rest[i];
                out_len += 1;
                i += 1;
            }
        }
        return buf[0..out_len];
    }
    if (!std.mem.startsWith(u8, trimmed, "/")) return null;
    if (trimmed.len > buf.len) return null;
    if (std.mem.findAny(u8, trimmed, "\n\x00") != null) return null;
    @memcpy(buf[0..trimmed.len], trimmed);
    return buf[0..trimmed.len];
}

fn hex_digit(byte: u8) ?u4 {
    return switch (byte) {
        '0'...'9' => @intCast(byte - '0'),
        'a'...'f' => @intCast(byte - 'a' + 10),
        'A'...'F' => @intCast(byte - 'A' + 10),
        else => null,
    };
}

/// Recognize an existing local path dropped or pasted as text.
/// reference: src/gui/app_attach.odin:169 (`attach_drop_path`)
pub fn drop_path(io: std.Io, buf: []u8, text: []const u8) ?[]const u8 {
    const parsed = parse_file_path(buf, text) orelse return null;
    if (std.mem.findAny(u8, parsed, "\n\x00") != null) return null;
    _ = std.Io.Dir.cwd().statFile(io, parsed, .{}) catch return null;
    return parsed;
}

/// Format an `@path ` mention relative to `root` when inside it, appending `/` for folders
/// and quoting paths with whitespace, `:` or backticks.
/// reference: src/attach/attach.odin:131 (`mention`)
pub fn format_mention(buf: []u8, path: []const u8, root: []const u8, is_dir: bool) ?[]const u8 {
    var rel = path;
    if (root.len > 0 and std.mem.startsWith(u8, rel, root) and
        rel.len > root.len and rel[root.len] == '/')
    {
        rel = rel[root.len + 1 ..];
    }
    rel = std.mem.trimEnd(u8, rel, "/");
    if (rel.len == 0) return null;
    const slash: []const u8 = if (is_dir) "/" else "";
    if (needs_mention_quotes(rel)) {
        return std.mem.print(buf, "@\"{s}{s}\" ", .{ rel, slash }) catch null;
    }
    return std.mem.print(buf, "@{s}{s} ", .{ rel, slash }) catch null;
}

fn needs_mention_quotes(path: []const u8) bool {
    var idx: usize = 0;
    while (idx < path.len) {
        const len = std.unicode.utf8ByteSequenceLength(path[idx]) catch 1;
        const end = @min(idx + len, path.len);
        const cp = std.unicode.utf8Decode(path[idx..end]) catch path[idx];
        if (cp == ':' or cp == '`' or cp == ' ' or cp == '\t' or cp == '\n' or
            cp == '\r' or cp == 0x00A0 or cp == 0x2000 or cp == 0x3000)
        {
            return true;
        }
        idx = end;
    }
    return false;
}

/// Whole-entry check inside blank-line-joined withdrawn text (`\n\n` separator).
/// reference: src/attach/attach.odin:186 (`has_entry`)
pub fn has_entry(restored: []const u8, entry: []const u8) bool {
    if (entry.len == 0) return false;
    return find_entry(restored, entry) != null;
}

fn find_entry(restored: []const u8, entry: []const u8) ?usize {
    if (entry.len == 0 or restored.len < entry.len) return null;
    var pos: usize = 0;
    while (pos <= restored.len - entry.len) {
        const found = std.mem.findPos(u8, restored, pos, entry) orelse return null;
        const at_start = found == 0 or
            (found >= 2 and std.mem.eql(u8, restored[found - 2 .. found], "\n\n"));
        const after = found + entry.len;
        const at_end = after == restored.len or
            (after + 2 <= restored.len and std.mem.eql(u8, restored[after .. after + 2], "\n\n"));
        if (at_start and at_end) return found;
        pos = found + 1;
    }
    return null;
}

/// Remove a whole entry from blank-line-joined `restored`.
/// reference: src/attach/attach.odin:162 (`drop_entry`)
pub fn drop_entry(
    arena: Allocator,
    restored: []const u8,
    entry: []const u8,
) Allocator.Error![]const u8 {
    const at = find_entry(restored, entry) orelse return arena.dupe(u8, restored);
    if (restored.len == entry.len) return "";
    const after = at + entry.len;
    if (at == 0) return arena.dupe(u8, restored[after + 2 ..]);
    if (after == restored.len) return arena.dupe(u8, restored[0 .. at - 2]);
    return arena.print("{s}{s}", .{ restored[0..at], restored[after + 2 ..] });
}

/// Replace a whole entry inside blank-line-joined `restored` with `with`.
/// reference: src/attach/attach.odin:173 (`replace_entry`)
pub fn replace_entry(
    arena: Allocator,
    restored: []const u8,
    entry: []const u8,
    with: []const u8,
) Allocator.Error![]const u8 {
    const at = find_entry(restored, entry) orelse return arena.dupe(u8, restored);
    const after = at + entry.len;
    return arena.print("{s}{s}{s}", .{ restored[0..at], with, restored[after..] });
}

/// Format an attachment error using the reference message wording.
/// reference: src/gui/app_attach.odin:175 (`attach_error`), src/i18n/i18n.odin:1796-1799
pub fn format_error(buf: []u8, err: Error, name: []const u8) []const u8 {
    const label = if (name.len > 0) name else "image";
    const limit_mib: u32 = PROMPT_BYTES_MAX >> 20;
    return switch (err) {
        error.TooLarge => std.mem.print(buf, "{s} is over {d} MiB", .{ label, limit_mib }) catch
            describe(err),
        error.TooMany => std.mem.print(buf, "at most {d} images per message", .{COUNT_MAX}) catch
            describe(err),
        error.TooMuch => std.mem.print(
            buf,
            "images of one message are over {d} MiB together",
            .{limit_mib},
        ) catch describe(err),
        error.Unreadable => std.mem.print(buf, "cannot read {s}", .{label}) catch describe(err),
        else => describe(err),
    };
}

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NotImage => "The file is not a supported image",
        error.TooLarge => "Images in one prompt must fit in 2 MiB",
        error.TooMany => "A prompt can have at most 8 images",
        error.TooMuch => "images of one message are over 2 MiB together",
        error.StorageFull => "The image history is full",
        error.NoRoom => "There is no room for the image chip",
        error.Unreadable => "Could not read the image",
        error.OutOfMemory => "Not enough memory for the image",
    };
}

const testing = std.testing;
const PNG_TEST = "\x89PNG\r\n\x1a\n";
const JPEG_TEST = "\xff\xd8\xff";

fn test_chip(images: *Images, scratch: []u8, data: []const u8) Error![]const u8 {
    return images.insert(testing.allocator, scratch, .{
        .source = "same-name.png",
        .data = data,
        .text = "",
        .caret = 0,
    });
}

test "composer images: the reference numbers unique images in first-use order" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var first_buffer: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    var second_buffer: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const first = try test_chip(&images, &first_buffer, PNG_TEST);
    const second = try test_chip(&images, &second_buffer, JPEG_TEST);
    const text = try alloc.print("\tsee {s}and {s}or {s}\n", .{ second, first, second });
    const input = try images.payload(alloc, text);
    try testing.expectEqualStrings("see [Image #1] and [Image #2] or [Image #1]", input.text);
    const packed_images = input.images orelse return error.ExpectedImages;
    try testing.expectEqual(2, packed_images.len);
    try testing.expectEqualStrings("image/jpeg", packed_images[0].mime_type);
    try testing.expectEqualStrings("/9j/", packed_images[0].base64);
    try testing.expectEqualStrings("image/png", packed_images[1].mime_type);
    try testing.expectEqualStrings("iVBORw0KGgo=", packed_images[1].base64);
    const after_delete = try images.payload(alloc, "see no image");
    try testing.expectEqual(null, after_delete.images);
    try testing.expectEqualStrings("see no image", after_delete.text);
}

test "composer images: a failed image does not enter the store" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    try testing.expectError(error.NotImage, test_chip(&images, &scratch, "not a PNG"));
    try testing.expectError(error.Unreadable, test_chip(&images, &scratch, ""));
    try testing.expectError(error.NoRoom, test_chip(&images, scratch[0..1], PNG_TEST));
    try testing.expectEqual(0, images.entries.len);
    try testing.expectEqual(0, images.bytes.items.len);
}

test "composer images: the count cap rejects a ninth image" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    const chip_bytes = mention.CHIP_BYTES_MAX + 2;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var scratch: [chip_bytes]u8 = undefined;
    for (0..COUNT_MAX) |_| {
        const chip = try test_chip(&images, &scratch, PNG_TEST);
        try text.appendSlice(testing.allocator, chip);
    }
    try testing.expectError(error.TooMany, images.insert(testing.allocator, &scratch, .{
        .source = null,
        .data = PNG_TEST,
        .text = text.items,
        .caret = @intCast(text.items.len),
    }));
    try testing.expectEqual(COUNT_MAX, images.entries.len);
}

test "composer images: image bytes over the prompt cap are refused" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    const data = try testing.allocator.alloc(u8, PROMPT_BYTES_MAX + 1);
    defer testing.allocator.free(data);
    @memcpy(data[0..PNG_TEST.len], PNG_TEST);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    try testing.expectError(error.TooLarge, test_chip(&images, &scratch, data));
}

test "composer images: a persisted text draft does not refer to an in-memory image ID" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const token = try test_chip(&images, &scratch, PNG_TEST);
    const text = try arena.allocator().print("{s}after", .{token});
    const draft = try images.draft_text(arena.allocator(), .{
        .text = text,
        .caret = @intCast(text.len - 1),
    });
    try testing.expectEqualStrings(" after", draft.text);
    try testing.expectEqual(5, draft.caret);
}

fn make_test_png(
    arena: Allocator,
    w: c_int,
    h: c_int,
    seed: u32,
    noisy: bool,
) ![]const u8 {
    const count = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    const pixels = try arena.alloc(u8, count * RGBA_BYTES);
    var state: u32 = seed;
    const width: usize = @intCast(w);
    const words = std.mem.bytesAsSlice(u32, pixels);
    for (words, 0..) |*word, i| {
        if (noisy) {
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            const x = i % width;
            const y = i / width;
            // Structured bands plus fine texture so PNG stays > 2 MiB while JPEG shrinks cleanly.
            const r: u8 = @truncate(((x / 8) *% 17 +% (y / 8) *% 31 +% (state & 0x3f)));
            const g: u8 = @truncate(((x / 6) *% 23 +% (y / 10) *% 13 +% ((state >> 8) & 0x3f)));
            const b: u8 = @truncate(((x / 12) *% 11 +% (y / 6) *% 29 +% ((state >> 16) & 0x3f)));
            const a: u8 = if (y < 16) 128 else 255;
            word.* = std.mem.readInt(u32, &.{ r, g, b, a }, .little);
        } else {
            const x = i % width;
            const y = i / width;
            const band: u8 = if ((y / 32) % 2 == 0) 240 else 32;
            const accent: u8 = if ((x / 64) % 4 == 0) 96 else band;
            word.* = std.mem.readInt(u32, &.{ band, accent, band, 255 }, .little);
        }
    }
    return (try encode_png(arena, pixels, w, h)) orelse error.EncodeFailed;
}

fn make_test_jpeg(arena: Allocator, w: c_int, h: c_int, seed: u32) ![]const u8 {
    const count = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    const rgb = try arena.alloc(u8, count * RGB_BYTES);
    var state: u32 = seed;
    const width: usize = @intCast(w);
    for (0..count) |i| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        const x = i % width;
        const y = i / width;
        rgb[i * 3 + 0] = @truncate((x / 8) *% 19 +% (state & 0x3f));
        rgb[i * 3 + 1] = @truncate((y / 8) *% 23 +% ((state >> 8) & 0x3f));
        rgb[i * 3 + 2] = @truncate(((x + y) / 10) *% 13 +% ((state >> 16) & 0x3f));
    }
    return (try encode_jpeg(arena, rgb, w, h, 95)) orelse error.EncodeFailed;
}

fn expect_decodable_image(data: []const u8, max_side: c_int) !struct { w: c_int, h: c_int } {
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    const len: c_int = @intCast(data.len);
    try testing.expect(stb.stbi_info_from_memory(data.ptr, len, &w, &h, &comp) != 0);
    try testing.expect(w > 0 and h > 0);
    try testing.expect(@max(w, h) <= max_side);
    return .{ .w = w, .h = h };
}

test "composer images: oversized retina PNG reads, shrinks, updates mime and fits wire cap" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const raw_png = try make_test_png(alloc, 2800, 1800, 0x9e3779b9, true);
    try testing.expect(raw_png.len > PROMPT_BYTES_MAX);
    try testing.expect(raw_png.len <= READ_BYTES_MAX);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "retina.png", .data = raw_png });
    const abs_path = try tmp.dir.realPathFileAlloc(testing.io, "retina.png", alloc);

    const disk_bytes = try read_file(testing.io, testing.allocator, abs_path);
    defer testing.allocator.free(disk_bytes);
    try testing.expectEqualSlices(u8, raw_png, disk_bytes);

    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const chip = try images.insert(testing.allocator, &scratch, .{
        .source = "Screenshot.png",
        .data = disk_bytes,
        .text = "",
        .caret = 0,
    });

    const id = images.image_id(std.mem.trim(u8, chip, " ")).?;
    const stored = images.content(id);
    try testing.expect(stored.len <= PROMPT_BYTES_MAX);
    const sniffed = Mime.sniff(stored).?;
    try testing.expect(sniffed == .png or sniffed == .jpeg);
    _ = try expect_decodable_image(stored, SHRINK_MAX_SIDE);

    const input = try images.payload(alloc, chip);
    const imgs = input.images orelse return error.ExpectedImages;
    try testing.expectEqual(@as(usize, 1), imgs.len);
    try testing.expectEqualStrings(sniffed.name(), imgs[0].mime_type);
    try testing.expect(imgs[0].base64.len + 64 * 1024 < wire.MESSAGE_BYTES_MAX);
}

test "composer images: four retina screenshots over 1 MiB each fit in one prompt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var prompt: std.ArrayList(u8) = .empty;
    defer prompt.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;

    const seeds = [_]u32{ 0x13579bdf, 0x2468ace1, 0x369cf258, 0x7fedcba9 };
    for (seeds) |seed| {
        const raw_png = try make_test_png(alloc, 1600, 1000, seed, true);
        try testing.expect(raw_png.len > 1024 * 1024);
        const chip = try images.insert(testing.allocator, &scratch, .{
            .source = null,
            .data = raw_png,
            .text = prompt.items,
            .caret = @intCast(prompt.items.len),
        });
        try prompt.appendSlice(testing.allocator, chip);
    }

    const scanned = try images.scan(prompt.items);
    try testing.expectEqual(@as(u8, 4), scanned.count);
    try testing.expect(scanned.bytes <= PROMPT_BYTES_MAX);

    const input = try images.payload(alloc, prompt.items);
    const imgs = input.images orelse return error.ExpectedImages;
    try testing.expectEqual(@as(usize, 4), imgs.len);
    var total_base64: usize = 0;
    for (imgs, 0..) |img, idx| {
        const stored = images.content(scanned.ids[idx]);
        const sniffed = Mime.sniff(stored).?;
        try testing.expectEqualStrings(sniffed.name(), img.mime_type);
        _ = try expect_decodable_image(stored, SHRINK_MAX_SIDE);
        total_base64 += img.base64.len;
    }
    try testing.expect(total_base64 + 64 * 1024 < wire.MESSAGE_BYTES_MAX);
}

test "composer images: crisp retina UI PNG stays PNG when scaled PNG fits budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const ui_png = try make_test_png(alloc, 1800, 1100, 1, false);
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const chip = try images.insert(testing.allocator, &scratch, .{
        .source = "ui.png",
        .data = ui_png,
        .text = "",
        .caret = 0,
    });

    const id = images.image_id(std.mem.trim(u8, chip, " ")).?;
    const stored = images.content(id);
    try testing.expectEqual(Mime.png, Mime.sniff(stored).?);
    const dims = try expect_decodable_image(stored, SHRINK_MAX_SIDE);
    try testing.expectEqual(SHRINK_MAX_SIDE, dims.w);
    try testing.expect(stored.len <= SHRINK_TARGET_BYTES);
}

test "composer images: small valid PNG stays lossless and byte-identical" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const small_png = try make_test_png(alloc, 64, 48, 0x42424242, true);
    try testing.expect(small_png.len <= SHRINK_TARGET_BYTES);

    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const chip = try images.insert(testing.allocator, &scratch, .{
        .source = "small.png",
        .data = small_png,
        .text = "",
        .caret = 0,
    });
    const id = images.image_id(std.mem.trim(u8, chip, " ")).?;
    try testing.expectEqualSlices(u8, small_png, images.content(id));
}

test "composer images: payloads over 40 MiB fail read_file and insert with TooLarge" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "huge.png", .{});
    defer file.close(testing.io);
    try file.setLength(testing.io, @as(u64, READ_BYTES_MAX) + 1);
    const abs_path = try tmp.dir.realPathFileAlloc(testing.io, "huge.png", testing.allocator);
    defer testing.allocator.free(abs_path);
    try testing.expectError(error.TooLarge, read_file(testing.io, testing.allocator, abs_path));

    const huge = try testing.allocator.alloc(u8, @as(usize, READ_BYTES_MAX) + 1);
    defer testing.allocator.free(huge);
    @memcpy(huge[0..PNG_TEST.len], PNG_TEST);
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    try testing.expectError(error.TooLarge, test_chip(&images, &scratch, huge));
}

test "composer images: unrotated large JPEG shrinks; EXIF-rotated JPEG is left untouched" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const big_jpg = try make_test_jpeg(alloc, 2400, 1600, 0x55aa33cc);
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const chip = try images.insert(testing.allocator, &scratch, .{
        .source = "photo.jpg",
        .data = big_jpg,
        .text = "",
        .caret = 0,
    });
    const id = images.image_id(std.mem.trim(u8, chip, " ")).?;
    const stored = images.content(id);
    try testing.expectEqual(Mime.jpeg, Mime.sniff(stored).?);
    _ = try expect_decodable_image(stored, SHRINK_MAX_SIDE);

    // Minimal JPEG APP1 Exif header with Orientation tag (0x0112): 6 = rotated, 1 = normal.
    const exif_rot6 = [_]u8{
        0xff, 0xd8, 0xff, 0xe1, 0x00, 0x22,
        'E',  'x',  'i',  'f',  0x00, 0x00,
        'I',  'I',  0x2a, 0x00, 0x08, 0x00,
        0x00, 0x00, 0x01, 0x00, 0x12, 0x01,
        0x03, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00,
    };
    var exif_rot1 = exif_rot6;
    exif_rot1[30] = 0x01;
    try testing.expect(jpeg_has_exif_transform(&exif_rot6));
    try testing.expect(!jpeg_has_exif_transform(&exif_rot1));

    const small_jpg = try make_test_jpeg(alloc, 1800, 1200, 0x11223344);
    const rotated = try std.mem.concat(alloc, u8, &.{ &exif_rot6, small_jpg[2..] });
    if (rotated.len <= PROMPT_BYTES_MAX) {
        var rot_images: Images = .empty;
        defer rot_images.deinit(testing.allocator);
        const rot_chip = try rot_images.insert(testing.allocator, &scratch, .{
            .source = "rotated.jpg",
            .data = rotated,
            .text = "",
            .caret = 0,
        });
        const rot_id = rot_images.image_id(std.mem.trim(u8, rot_chip, " ")).?;
        try testing.expectEqualSlices(u8, rotated, rot_images.content(rot_id));
    }
}

fn make_test_ihdr_png(width: u32, height: u32) [45]u8 {
    var out: [45]u8 = undefined;
    @memcpy(out[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, out[8..12], 13, .big);
    @memcpy(out[12..16], "IHDR");
    std.mem.writeInt(u32, out[16..20], width, .big);
    std.mem.writeInt(u32, out[20..24], height, .big);
    out[24] = 8;
    out[25] = 6;
    out[26] = 0;
    out[27] = 0;
    out[28] = 0;
    const ihdr_crc = std.hash.Crc32.hash(out[12..29]);
    std.mem.writeInt(u32, out[29..33], ihdr_crc, .big);
    std.mem.writeInt(u32, out[33..37], 0, .big);
    @memcpy(out[37..41], "IEND");
    const iend_crc = std.hash.Crc32.hash(out[37..41]);
    std.mem.writeInt(u32, out[41..45], iend_crc, .big);
    return out;
}

test "composer images: full_resolution toggle keeps original PNG dimensions and enforces caps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A 2200x1400 crisp UI PNG exceeds SHRINK_MAX_SIDE (1568) while fitting PROMPT_BYTES_MAX.
    const raw_png = try make_test_png(alloc, 2200, 1400, 0x55aa55aa, false);
    try testing.expect(raw_png.len <= PROMPT_BYTES_MAX);
    try testing.expectEqual(DecodeCapStatus.ok, check_decode_caps(raw_png));

    // Default (full_resolution = false) preserves downscaling behavior.
    var downscaled: Images = .empty;
    defer downscaled.deinit(testing.allocator);
    try testing.expect(!downscaled.full_resolution);
    try testing.expectEqual(ResolutionMode.downscale, downscaled.resolution_mode());
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const down_chip = try downscaled.insert(testing.allocator, &scratch, .{
        .source = "ui.png",
        .data = raw_png,
        .text = "",
        .caret = 0,
    });
    const down_id = downscaled.image_id(std.mem.trim(u8, down_chip, " ")).?;
    const down_dims = try expect_decodable_image(downscaled.content(down_id), SHRINK_MAX_SIDE);
    try testing.expectEqual(SHRINK_MAX_SIDE, down_dims.w);

    // Enabling full_resolution keeps the original bytes and dimensions intact.
    var full: Images = .empty;
    defer full.deinit(testing.allocator);
    full.full_resolution = true;
    try testing.expectEqual(ResolutionMode.full_resolution, full.resolution_mode());
    const full_chip = try full.insert(testing.allocator, &scratch, .{
        .source = "ui.png",
        .data = raw_png,
        .text = "",
        .caret = 0,
    });
    const full_id = full.image_id(std.mem.trim(u8, full_chip, " ")).?;
    const stored_full = full.content(full_id);
    try testing.expectEqualSlices(u8, raw_png, stored_full);
    const full_dims = try expect_decodable_image(stored_full, 2200);
    try testing.expectEqual(@as(c_int, 2200), full_dims.w);
    try testing.expectEqual(@as(c_int, 1400), full_dims.h);

    // Safe decode memory caps still reject extreme-dimension images even in full-resolution mode.
    const bomb_png = make_test_ihdr_png(10_000, 10_000);
    try testing.expectEqual(DecodeCapStatus.exceeds_memory_cap, check_decode_caps(&bomb_png));
    try testing.expectError(error.TooLarge, full.insert(testing.allocator, &scratch, .{
        .source = "bomb.png",
        .data = &bomb_png,
        .text = "",
        .caret = 0,
    }));
}
