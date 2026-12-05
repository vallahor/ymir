//! Normalize native macOS pasteboard representations before they reach the composer.
const std = @import("std");
const ImageStore = @import("image_store.zig");

const Ref = *const anyopaque;
const NumberType = enum(c_long) { signed_64 = 4 };
extern var kCGImagePropertyPixelWidth: Ref;
extern var kCGImagePropertyPixelHeight: Ref;
extern var kCFAllocatorNull: Ref;
extern fn CFDataCreateWithBytesNoCopy(?Ref, [*]const u8, isize, Ref) ?Ref;
extern fn CFDataCreateMutable(?Ref, isize) ?Ref;
extern fn CFRelease(Ref) void;
extern fn CFDictionaryGetValue(Ref, Ref) ?Ref;
extern fn CFNumberGetValue(Ref, NumberType, *i64) u8;
extern fn CFStringCreateWithCString(?Ref, [*:0]const u8, u32) ?Ref;
extern fn CFDataGetBytePtr(Ref) [*]const u8;
extern fn CFDataGetLength(Ref) isize;
extern fn CGImageSourceCreateWithData(Ref, ?Ref) ?Ref;
extern fn CGImageSourceCopyPropertiesAtIndex(Ref, usize, ?Ref) ?Ref;
extern fn CGImageDestinationCreateWithData(Ref, Ref, usize, ?Ref) ?Ref;
extern fn CGImageDestinationAddImageFromSource(Ref, Ref, usize, ?Ref) void;
extern fn CGImageDestinationFinalize(Ref) bool;

pub const INPUT_BYTES_MAX = 128 << 20;
pub const OUTPUT_BYTES_MAX = 2 << 20;
const Error = error{ OutOfMemory, Unreadable, TooLarge };

fn dimension(properties: Ref, key: Ref) Error!u64 {
    const number = CFDictionaryGetValue(properties, key) orelse return error.Unreadable;
    var value: i64 = 0;
    if (CFNumberGetValue(number, .signed_64, &value) == 0 or value <= 0) return error.Unreadable;
    return @intCast(value);
}

/// ImageIO reads the first raster. Check its dimensions before asking it to transcode.
/// Only normalized PNG bytes leave the paste boundary, never TIFF/HEIC labeled as PNG.
pub fn png(gpa: std.mem.Allocator, bytes: []const u8) Error![]u8 {
    if (bytes.len > INPUT_BYTES_MAX) return error.TooLarge;
    const len_in: isize = @intCast(bytes.len);
    const data = CFDataCreateWithBytesNoCopy(null, bytes.ptr, len_in, kCFAllocatorNull) orelse
        return error.OutOfMemory;
    defer CFRelease(data);
    const source = CGImageSourceCreateWithData(data, null) orelse return error.Unreadable;
    defer CFRelease(source);
    const props = CGImageSourceCopyPropertiesAtIndex(source, 0, null) orelse
        return error.Unreadable;
    defer CFRelease(props);
    const limits: ImageStore.Limits = .{};
    const width = try dimension(props, kCGImagePropertyPixelWidth);
    const height = try dimension(props, kCGImagePropertyPixelHeight);
    if (width > limits.width_max or height > limits.height_max) return error.TooLarge;
    if (width * height > limits.decoded_bytes_max / 4) return error.TooLarge;
    const output = CFDataCreateMutable(null, 0) orelse return error.OutOfMemory;
    defer CFRelease(output);
    const uti = CFStringCreateWithCString(null, "public.png", 0x08000100) orelse
        return error.OutOfMemory;
    defer CFRelease(uti);
    const dest = CGImageDestinationCreateWithData(output, uti, 1, null) orelse
        return error.Unreadable;
    defer CFRelease(dest);
    CGImageDestinationAddImageFromSource(dest, source, 0, null);
    if (!CGImageDestinationFinalize(dest)) return error.Unreadable;
    const len = CFDataGetLength(output);
    if (len <= 0) return error.Unreadable;
    if (len > OUTPUT_BYTES_MAX) return error.TooLarge;
    return gpa.dupe(u8, CFDataGetBytePtr(output)[0..@intCast(len)]);
}

test "image paste: native TIFF and HEIC become drawable PNGs" {
    // skip: macOS-only test.
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var store: ImageStore = .init(.{});
    defer store.deinit(gpa);
    const fixtures = .{ @embedFile("testdata/paste.tiff"), @embedFile("testdata/paste.heic") };
    inline for (fixtures, .{ 1, 32 }) |fixture, side| {
        const bytes = try png(gpa, fixture);
        defer gpa.free(bytes);
        try std.testing.expect(std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n"));
        const id = try store.register(gpa, bytes);
        const view = store.resolve(gpa, id) orelse return error.ImageUnavailable;
        try std.testing.expectEqual(side, view.dimensions.width);
        try std.testing.expectEqual(side, view.dimensions.height);
    }
}
