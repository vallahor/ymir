//! Bounded encoded image storage and an LRU of decoded RGBA textures.
const std = @import("std");
const ymui = @import("ymui");
const wuffs = @import("wuffs_c");
const ImageStore = @This();
const assert = std.debug.assert;

pub const ImageId = ymui.command.ImageId;
pub const ENTRIES_MAX = 1024;
/// The frames a decoded texture stays after its last draw. Then `begin_frame` frees it, and
/// the next draw decodes it again from the kept encoded bytes. A frame is drawn only on a
/// change, so 600 frames are at least 10 s of scroll or animation at 60 Hz: an image scrolled
/// past and back keeps its texture, and the images of a session left behind go.
pub const TEXTURE_IDLE_FRAMES: u64 = 600;
const PNG_MAGIC = "\x89PNG\r\n\x1a\n";
const JPEG_MAGIC = "\xff\xd8\xff";

pub const Limits = struct {
    width_max: u32 = 8192,
    height_max: u32 = 8192,
    encoded_bytes_max: u32 = 8 * 1024 * 1024,
    registered_bytes_max: u32 = 64 * 1024 * 1024,
    decoded_bytes_max: u32 = 96 * 1024 * 1024,
    work_bytes_max: u32 = 64 * 1024 * 1024,
    texture_bytes_max: u32 = 96 * 1024 * 1024,
};

pub const Dimensions = struct {
    width: u32,
    height: u32,

    pub fn size(dimensions: Dimensions) ymui.metrics.Size {
        return .{
            .width = @floatFromInt(dimensions.width),
            .height = @floatFromInt(dimensions.height),
        };
    }
};

pub const Failure = ymui.images.Failure;
pub const Info = union(enum) { ready: Dimensions, failed: Failure };
pub const RegisterError = std.mem.Allocator.Error || error{ StoreFull, EncodedStorageFull };

/// An owned device resource. Only the backend that created it can use it.
pub const Native = struct {
    handle: *anyopaque,
    destroy: *const fn (*anyopaque) void,
};

pub const Texture = union(enum) { rgba: []const u8, native: Native };
pub const View = struct { dimensions: Dimensions, texture: Texture };

const Encoded = struct { start: u32, len: u32 };
const Ready = struct {
    encoded: Encoded,
    dimensions: Dimensions,
    bytes: u32,
    texture: ?Texture = null,
    used: u64 = 0,
    /// The frame of the last use (`ImageStore.frame`).
    used_frame: u64 = 0,
};
const Entry = union(enum) { ready: Ready, failed: Failure };
/// A decode of encoded bytes; a ready view holds RGBA pixels that its owner frees.
pub const Decoded = union(enum) {
    ready: View,
    failed: Failure,

    /// Frees the pixels of a decode that no store took.
    pub fn deinit(decoded: Decoded, gpa: std.mem.Allocator) void {
        switch (decoded) {
            .ready => |view| release(gpa, view.texture),
            .failed => {},
        }
    }
};

limits: Limits,
entries: std.MultiArrayList(Entry) = .empty,
encoded: std.ArrayList(u8) = .empty,
texture_bytes: u32 = 0,
clock: u64 = 0,
/// The frames started (`begin_frame`).
frame: u64 = 0,
/// The ready ids that a draw found with no texture: their decode runs off the UI thread
/// (`ImageJobs`), and `adopt` takes its pixels.
wanted: std.bit_set.Static(ENTRIES_MAX) = .empty,

pub fn init(limits: Limits) ImageStore {
    return .{ .limits = limits };
}

pub fn deinit(store: *ImageStore, gpa: std.mem.Allocator) void {
    const entries = store.entries.slice();
    assert(entries.len <= ENTRIES_MAX);
    for (0..entries.len) |index| switch (entries.get(index)) {
        .ready => |ready| if (ready.texture) |texture| release(gpa, texture),
        .failed => {},
    };
    store.entries.deinit(gpa);
    store.encoded.deinit(gpa);
    store.* = undefined;
}

/// Drop the device textures after a renderer reset. Encoded data and ids stay valid.
pub fn invalidate_native(store: *ImageStore, gpa: std.mem.Allocator) void {
    const entries = store.entries.slice();
    assert(entries.len <= ENTRIES_MAX);
    for (entries.items(.tags), entries.items(.data)) |tag, *data| {
        if (tag != .ready) continue;
        const ready = &data.ready;
        const texture = ready.texture orelse continue;
        if (texture != .native) continue;
        release(gpa, texture);
        ready.texture = null;
        store.texture_bytes -= ready.bytes;
    }
}

/// Starts a frame: frees the textures that no draw used in the last `TEXTURE_IDLE_FRAMES`
/// frames. Ids and encoded data stay valid.
pub fn begin_frame(store: *ImageStore, gpa: std.mem.Allocator) void {
    store.frame += 1;
    if (store.texture_bytes == 0) return;
    const entries = store.entries.slice();
    assert(entries.len <= ENTRIES_MAX);
    for (entries.items(.tags), entries.items(.data)) |tag, *data| {
        if (tag != .ready) continue;
        const ready = &data.ready;
        const texture = ready.texture orelse continue;
        if (store.frame - ready.used_frame <= TEXTURE_IDLE_FRAMES) continue;
        release(gpa, texture);
        ready.texture = null;
        store.texture_bytes -= ready.bytes;
    }
}

/// Register a copy of an encoded PNG or JPEG. Bad images get an id with permanent failure.
/// The id is local to this store and stays valid until deinit, even after texture eviction.
pub fn register(
    store: *ImageStore,
    gpa: std.mem.Allocator,
    bytes: []const u8,
) RegisterError!ImageId {
    if (store.entries.len >= ENTRIES_MAX) return error.StoreFull;
    return store.insert(gpa, bytes, try decode(store.limits, gpa, bytes));
}

/// Register a copy of `bytes` with `decoded`, their decode (made off the UI thread). The
/// store takes the pixels, also on an error.
pub fn insert(
    store: *ImageStore,
    gpa: std.mem.Allocator,
    bytes: []const u8,
    decoded: Decoded,
) RegisterError!ImageId {
    errdefer decoded.deinit(gpa);
    const index = store.entries.len;
    if (index >= ENTRIES_MAX) return error.StoreFull;
    if (index == store.entries.capacity) {
        const capacity = @min(ENTRIES_MAX, @max(8, 2 * index));
        try store.entries.setCapacity(gpa, capacity);
    }
    const id: ImageId = @fromBackingInt(@as(u32, @intCast(index)));
    switch (decoded) {
        .failed => |failure| store.entries.appendAssumeCapacity(.{ .failed = failure }),
        .ready => |view| {
            const start = store.encoded.items.len;
            if (bytes.len > store.limits.registered_bytes_max - start) {
                return error.EncodedStorageFull;
            }
            const needed = start + bytes.len;
            if (needed > store.encoded.capacity) {
                const capacity = @max(needed, store.encoded.capacity +| store.encoded.capacity);
                const capped = @min(capacity, store.limits.registered_bytes_max);
                try store.encoded.ensureTotalCapacityPrecise(gpa, capped);
            }
            errdefer comptime unreachable;
            store.encoded.appendSliceAssumeCapacity(bytes);
            store.entries.appendAssumeCapacity(.{ .ready = .{
                .encoded = .{ .start = @intCast(start), .len = @intCast(bytes.len) },
                .dimensions = view.dimensions,
                .bytes = @intCast(view.texture.rgba.len),
            } });
            const ready = &store.entries.items(.data)[index].ready;
            store.cache(gpa, ready, view.texture);
        },
    }
    return id;
}

pub fn info(store: *const ImageStore, id: ImageId) ?Info {
    const index = @backingInt(id);
    if (index >= store.entries.len) return null;
    return switch (store.entries.get(index)) {
        .failed => |failure| .{ .failed = failure },
        .ready => |ready| .{ .ready = ready.dimensions },
    };
}

/// The view lasts until the next mutation of this store. An absent or failed id has no view,
/// and a ready id with no texture has none until `adopt` takes its decode: the draw does not
/// decode, it marks the id `wanted`.
pub fn resolve(store: *ImageStore, id: ImageId) ?View {
    const index = @backingInt(id);
    const entries = store.entries.slice();
    if (index >= entries.len) return null;
    if (entries.items(.tags)[index] != .ready) return null;
    const ready = &entries.items(.data)[index].ready;
    const texture = ready.texture orelse {
        store.wanted.set(index);
        return null;
    };
    store.touch(ready);
    return .{ .dimensions = ready.dimensions, .texture = texture };
}

/// The kept encoded bytes of the ready id `id`; they last until the next mutation of this
/// store.
pub fn encoded_of(store: *const ImageStore, id: ImageId) []const u8 {
    const index = @backingInt(id);
    assert(index < store.entries.len);
    assert(store.entries.items(.tags)[index] == .ready);
    const span = store.entries.items(.data)[index].ready.encoded;
    return store.encoded.items[span.start..][0..span.len];
}

/// Takes `decoded`, the decode of `encoded_of(id)` for a ready id with no texture: its pixels
/// become the texture, or the id fails for good.
pub fn adopt(store: *ImageStore, gpa: std.mem.Allocator, id: ImageId, decoded: Decoded) void {
    const index = @backingInt(id);
    const entries = store.entries.slice();
    assert(index < entries.len);
    assert(entries.items(.tags)[index] == .ready);
    const ready = &entries.items(.data)[index].ready;
    assert(ready.texture == null);
    store.wanted.unset(index);
    switch (decoded) {
        .failed => |failure| store.entries.set(index, .{ .failed = failure }),
        .ready => |view| {
            assert(view.texture.rgba.len == ready.bytes);
            store.cache(gpa, ready, view.texture);
        },
    }
}

/// Replace the resolved pixel buffer with a device texture of the same size. Takes ownership.
pub fn promote(store: *ImageStore, gpa: std.mem.Allocator, id: ImageId, native: Native) void {
    const entries = store.entries.slice();
    const index = @backingInt(id);
    assert(index < entries.len);
    assert(entries.items(.tags)[index] == .ready);
    const ready = &entries.items(.data)[index].ready;
    const texture = ready.texture.?;
    assert(texture == .rgba);
    release(gpa, texture);
    ready.texture = .{ .native = native };
}

fn release(gpa: std.mem.Allocator, texture: Texture) void {
    switch (texture) {
        .rgba => |pixels| gpa.free(pixels),
        .native => |native| native.destroy(native.handle),
    }
}

fn touch(store: *ImageStore, ready: *Ready) void {
    store.clock += 1;
    ready.used = store.clock;
    ready.used_frame = store.frame;
}

fn cache(store: *ImageStore, gpa: std.mem.Allocator, ready: *Ready, texture: Texture) void {
    assert(ready.texture == null);
    assert(ready.bytes <= store.limits.texture_bytes_max);
    const target = store.limits.texture_bytes_max - ready.bytes;
    for (0..ENTRIES_MAX) |_| {
        if (store.texture_bytes <= target) break;
        store.evict(gpa);
    }
    assert(store.texture_bytes <= target);
    store.texture_bytes += ready.bytes;
    ready.texture = texture;
    store.touch(ready);
}

/// Frees cached decoded textures under memory pressure; returns bytes released.
/// When `aggressive` is true, evicts all textures; otherwise trims down to half budget.
pub fn trim_textures(store: *ImageStore, gpa: std.mem.Allocator, aggressive: bool) u64 {
    const before = store.texture_bytes;
    const target: u64 = if (aggressive) 0 else store.limits.texture_bytes_max / 2;
    for (0..ENTRIES_MAX) |_| {
        if (store.texture_bytes <= target) break;
        store.evict(gpa);
    }
    return before -| store.texture_bytes;
}

fn evict(store: *ImageStore, gpa: std.mem.Allocator) void {
    const entries = store.entries.slice();
    assert(entries.len <= ENTRIES_MAX);
    var oldest: ?u32 = null;
    var use: u64 = store.clock;
    const data = entries.items(.data);
    for (entries.items(.tags), data, 0..) |tag, value, index| {
        if (tag != .ready) continue;
        const ready = value.ready;
        if (ready.texture != null and ready.used <= use) {
            use = ready.used;
            oldest = @intCast(index);
        }
    }
    const ready = &data[oldest.?].ready;
    release(gpa, ready.texture.?);
    ready.texture = null;
    store.texture_bytes -= ready.bytes;
}
/// Decodes `bytes` within `limits`. It touches no store: a worker thread calls it.
pub fn decode(
    limits: Limits,
    gpa: std.mem.Allocator,
    bytes: []const u8,
) std.mem.Allocator.Error!Decoded {
    if (bytes.len > limits.encoded_bytes_max) return .{ .failed = .encoded_limit };
    const decoder = if (std.mem.startsWith(u8, bytes, PNG_MAGIC))
        wuffs.wuffs_png__decoder__alloc_as__wuffs_base__image_decoder()
    else if (std.mem.startsWith(u8, bytes, JPEG_MAGIC))
        wuffs.wuffs_jpeg__decoder__alloc_as__wuffs_base__image_decoder()
    else
        return .{ .failed = .format };
    const handle = decoder orelse return error.OutOfMemory;
    defer std.c.free(handle);
    var input: wuffs.wuffs_base__io_buffer = .{
        .data = .{ .ptr = @constCast(bytes.ptr), .len = bytes.len },
        .meta = .{ .wi = bytes.len, .ri = 0, .pos = 0, .closed = true },
    };
    var config: wuffs.wuffs_base__image_config = undefined;
    const header = wuffs.wuffs_base__image_decoder__decode_image_config(handle, &config, &input);
    if (header.repr != null) return .{ .failed = .decode };
    const width = wuffs.wuffs_base__pixel_config__width(&config.pixcfg);
    const height = wuffs.wuffs_base__pixel_config__height(&config.pixcfg);
    if (width == 0 or width > limits.width_max or height == 0 or height > limits.height_max) {
        return .{ .failed = .dimension_limit };
    }
    const area = @as(u64, width) * height;
    const bytes_max = @min(limits.decoded_bytes_max, limits.texture_bytes_max);
    if (area > @divFloor(bytes_max, 4)) return .{ .failed = .decoded_limit };
    const work_len = wuffs.wuffs_base__image_decoder__workbuf_len(handle).max_incl;
    if (work_len > limits.work_bytes_max) return .{ .failed = .work_limit };
    const work = try gpa.alloc(u8, @intCast(work_len));
    defer gpa.free(work);
    const pixels = try gpa.alloc(u8, @intCast(area * 4));
    errdefer gpa.free(pixels);
    if (!decode_pixels(handle, &input, width, height, work, pixels)) {
        gpa.free(pixels);
        return .{ .failed = .decode };
    }
    return .{ .ready = .{
        .dimensions = .{ .width = width, .height = height },
        .texture = .{ .rgba = pixels },
    } };
}

fn decode_pixels(
    handle: *wuffs.wuffs_base__image_decoder,
    input: *wuffs.wuffs_base__io_buffer,
    width: u32,
    height: u32,
    work: []u8,
    pixels: []u8,
) bool {
    var config: wuffs.wuffs_base__pixel_config = undefined;
    wuffs.wuffs_base__pixel_config__set(
        &config,
        wuffs.WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL,
        wuffs.WUFFS_BASE__PIXEL_SUBSAMPLING__NONE,
        width,
        height,
    );
    var output: wuffs.wuffs_base__pixel_buffer = undefined;
    const status = wuffs.wuffs_base__pixel_buffer__set_from_slice(
        &output,
        &config,
        wuffs.wuffs_base__make_slice_u8(pixels.ptr, pixels.len),
    );
    if (status.repr != null) return false;
    const frame = wuffs.wuffs_base__image_decoder__decode_frame(
        handle,
        &output,
        input,
        wuffs.WUFFS_BASE__PIXEL_BLEND__SRC,
        wuffs.wuffs_base__make_slice_u8(work.ptr, work.len),
        null,
    );
    return frame.repr == null;
}

test {
    _ = @import("image_store_test.zig");
}
