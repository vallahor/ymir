//! A read of an image for a model that takes images.
//!
//! The harness read refuses an image: its text names the type and size, and its details name
//! the file (`{"image":ABS,"mime":M,"bytes":N}`). When the model takes images, the agent turns
//! that refusal into a success: a text that names the file and an image part with its bytes.
//! A file over `READ_IMAGE_MAX` bytes, or one that does not read, keeps the refusal.
//! A PNG goes as it is: the server has no image codec to scale one down.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../providers/types.zig");
const tools_module = @import("tools.zig");

/// The most bytes of a file sent as an image (Anthropic: 5 MB of base64).
pub const READ_IMAGE_MAX: u32 = 3_750_000;

/// The fields of the read's details that name an image.
const Details = struct { image: []const u8 = "", mime: []const u8 = "" };

/// The image part for `result`, with `result` turned into its success text; null leaves
/// `result` as it is.
pub fn convert(
    arena: Allocator,
    io: std.Io,
    result: *tools_module.Result,
) Allocator.Error!?types.Image {
    if (!result.is_error or result.details.len == 0) return null;
    const details = std.json.parseFromSliceLeaky(Details, arena, result.details, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (details.image.len == 0 or details.mime.len == 0) return null;
    const data = std.Io.Dir.cwd().readFileAlloc(
        io,
        details.image,
        arena,
        .limited(READ_IMAGE_MAX + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (data.len == 0) return null;
    std.debug.assert(data.len <= READ_IMAGE_MAX);
    const encoder = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(data.len));
    _ = encoder.encode(encoded, data);
    const text = try arena.print("{s} ({s}, {d} bytes): the image follows.", .{
        details.image,
        details.mime,
        data.len,
    });
    result.text = text;
    result.is_error = false;
    return .{ .media_type = details.mime, .data = encoded };
}

const testing = std.testing;

/// The 16 bytes of a PNG head: enough for the read to name the file an image.
const PNG_HEAD = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";

fn refusal(arena: Allocator, path: []const u8, size: usize) Allocator.Error!tools_module.Result {
    return .{
        .text = "shot.png is an image",
        .is_error = true,
        .details = try arena.print("{{\"image\":{f},\"mime\":\"image/png\",\"bytes\":{d}}}", .{
            std.json.fmt(path, .{}),
            size,
        }),
    };
}

test "read image: a PNG becomes its text and its base64 part; the details stay" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.png", .data = PNG_HEAD });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "shot.png", arena);
    var result = try refusal(arena, path, PNG_HEAD.len);
    const details = result.details;
    const image = (try convert(arena, testing.io, &result)).?;
    try testing.expectEqualStrings("image/png", image.media_type);
    try testing.expectEqualStrings("iVBORw0KGgoAAAANSUhEUg==", image.data);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        try arena.print("{s} (image/png, 16 bytes): the image follows.", .{path}),
        result.text,
    );
    try testing.expectEqualStrings(details, result.details);
}

test "read image: a file at the limit goes; one byte over keeps the refusal" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try arena.alloc(u8, READ_IMAGE_MAX + 1);
    @memset(bytes, 0);
    @memcpy(bytes[0..PNG_HEAD.len], PNG_HEAD);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "at.png", .data = bytes[0..READ_IMAGE_MAX] });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "over.png", .data = bytes });
    const at = try tmp.dir.realPathFileAlloc(testing.io, "at.png", arena);
    var fits = try refusal(arena, at, READ_IMAGE_MAX);
    const image = (try convert(arena, testing.io, &fits)).?;
    try testing.expectEqual(5_000_000, image.data.len);
    try testing.expect(!fits.is_error);
    const over = try tmp.dir.realPathFileAlloc(testing.io, "over.png", arena);
    var refused = try refusal(arena, over, READ_IMAGE_MAX + 1);
    const before = refused;
    try testing.expectEqual(null, try convert(arena, testing.io, &refused));
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings(before.text, refused.text);
}

test "read image: a success, other details, a missing or empty file keep the result" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "empty.png", .data = "" });
    const empty = try tmp.dir.realPathFileAlloc(testing.io, "empty.png", arena);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const missing = try std.fs.path.join(arena, &.{ root, "gone.png" });
    var success: tools_module.Result = .{ .text = "ok", .details = "{\"image\":\"x\"}" };
    var no_image: tools_module.Result = .{ .text = "no", .is_error = true, .details = "{}" };
    var not_json: tools_module.Result = .{ .text = "no", .is_error = true, .details = "[" };
    var gone = try refusal(arena, missing, 16);
    var zero = try refusal(arena, empty, 0);
    for ([_]*tools_module.Result{ &success, &no_image, &not_json, &gone, &zero }) |result| {
        const before = result.*;
        try testing.expectEqual(null, try convert(arena, testing.io, result));
        try testing.expectEqual(before.is_error, result.is_error);
        try testing.expectEqualStrings(before.text, result.text);
    }
}
