//! A read of an image for a model that takes images.
//!
//! The harness read refuses an image: its text names the type and size, and its details name
//! the file (`{"image":ABS,"mime":M,"bytes":N}`). When the model takes images, the agent turns
//! that refusal into a success: a text that names the file and an image part with its bytes.
//! A PNG larger than `image_shrink.MAX_SIDE` goes scaled down first (the model scales it
//! anyway). A file that does not read, or one over `READ_IMAGE_MAX` bytes after the scale,
//! keeps the refusal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../providers/types.zig");
const tools_module = @import("tools.zig");
const image_shrink = @import("image_shrink.zig");
const stb = @import("stb_png");

/// The most bytes of a file sent as an image (Anthropic: 5 MB of base64).
pub const READ_IMAGE_MAX: u32 = 3_750_000;

/// The most bytes of a file read: a bigger PNG may still scale down under `READ_IMAGE_MAX`.
/// The bound of a pasted image in the reference (8 times 5 MiB).
const READ_FILE_MAX: u32 = 41_943_040;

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
        .limited(READ_FILE_MAX + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (data.len == 0) return null;
    std.debug.assert(data.len <= READ_FILE_MAX);
    var sent: []const u8 = data;
    var note: []const u8 = "";
    if (try image_shrink.shrink(arena, data)) |small| {
        sent = small;
        note = try arena.print(", scaled to {d} px on the long side", .{image_shrink.MAX_SIDE});
    }
    if (sent.len > READ_IMAGE_MAX) return null;
    const encoder = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(sent.len));
    _ = encoder.encode(encoded, sent);
    const text = try arena.print("{s} ({s}, {d} bytes{s}): the image follows.", .{
        details.image,
        details.mime,
        data.len,
        note,
    });
    result.text = text;
    result.is_error = false;
    return .{ .media_type = details.mime, .data = encoded };
}

/// Generalizes image extraction for both codemode `img{}` (multiple pre-encoded images on
/// `result.images`) and legacy `"read"` `{"image":...}` refusal details.
pub fn convert_all(
    arena: Allocator,
    io: std.Io,
    result: *tools_module.Result,
) Allocator.Error![]const types.Image {
    if (result.images.len > 0) return result.images;
    if (try convert(arena, io, result)) |single| {
        const out = try arena.alloc(types.Image, 1);
        out[0] = single;
        return out;
    }
    return &.{};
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

// reference: src/agent_core/read_image_test.odin:17
// The model and wire part (lines 26-69): which models take the image, and the image in the
// tool result on the Chat Completions, Responses and Anthropic bodies.
test "reference test_read_image: the models that take the image and the three wire bodies" {
    const chat = @import("../providers/chat.zig");
    const descriptor = @import("../providers/descriptor.zig");
    const adapter = @import("../providers/adapter.zig");
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // A text-only model and a GLM model without vision keep the refusal.
    try testing.expect(!chat.takes_images(descriptor.find("deepseek").?, "deepseek-chat"));
    try testing.expect(!chat.takes_images(descriptor.find("zai").?, "glm-4.6"));
    try testing.expect(chat.takes_images(descriptor.find("zai").?, "glm-4.5v"));
    try testing.expect(chat.takes_images(descriptor.find("openai").?, "gpt-x"));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.png", .data = PNG_HEAD });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "shot.png", arena);
    var result = try refusal(arena, path, PNG_HEAD.len);
    const image = (try convert(arena, testing.io, &result)).?;
    const parts = [_]types.ResultPart{ .{ .text = result.text }, .{ .image = image } };
    const messages = [_]types.Message{
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
            .id = "c1",
            .name = "read",
            .args_json = "{\"path\":\"shot.png\"}",
        } }} },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .call_id = "c1", .parts = &parts } }} },
    };
    const request: types.Request = .{ .model = "m", .messages = &messages };
    const data_url = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUg==";
    const cases = [_]struct { descriptor: *const descriptor.Descriptor, wants: []const []const u8 }{
        .{
            .descriptor = descriptor.find("openai").?,
            .wants = &.{"\"url\":\"" ++ data_url ++ "\""},
        },
        .{
            .descriptor = &descriptor.test_chatgpt_direct,
            .wants = &.{"\"input_image\",\"image_url\":\"" ++ data_url ++ "\""},
        },
        .{ .descriptor = descriptor.find("anthropic").?, .wants = &.{
            "\"tool_result\",\"tool_use_id\":\"c1\",\"content\":[{\"type\":\"text\",\"text\":",
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\"," ++
                "\"data\":\"iVBORw0KGgoAAAANSUhEUg==\"}}]",
        } },
    };
    for (cases) |case| {
        const body = try adapter.body_alloc(arena, &request, case.descriptor);
        for (case.wants) |want| {
            errdefer std.debug.print("{s}: {s} not in\n{s}\n", .{ case.descriptor.id, want, body });
            try testing.expect(std.mem.find(u8, body, want) != null);
        }
    }
}

/// Appends the bytes that stb_image_write gives to the list behind `context`.
fn collect(context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    const png: *std.ArrayList(u8) = @ptrCast(@alignCast(context.?));
    const bytes: [*]const u8 = @ptrCast(data.?);
    png.appendSlice(testing.allocator, bytes[0..@intCast(size)]) catch |err| switch (err) {
        error.OutOfMemory => @panic("out of memory in the test PNG"),
    };
}

// reference: src/agent_core/read_image_test.odin:72
test "read image: a PNG wider than MAX_SIDE goes scaled down; the text keeps the file's size" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const w: c_int = 3200;
    const h: c_int = 40;
    const pixels = try arena.alloc(u8, w * h * 4);
    var x: u32 = 2463534242;
    for (pixels) |*pixel| { // noise (xorshift): the PNG does not compress away
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        pixel.* = @truncate(x);
    }
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(testing.allocator);
    try testing.expect(stb.stbi_write_png_to_func(collect, &png, w, h, 4, pixels.ptr, w * 4) != 0);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wide.png", .data = png.items });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "wide.png", arena);
    var result = try refusal(arena, path, png.items.len);
    const image = (try convert(arena, testing.io, &result)).?;
    const note = "scaled to 1568 px on the long side): the image follows.";
    try testing.expect(std.mem.find(u8, result.text, note) != null);
    const decoder = std.base64.standard.Decoder;
    const data = try arena.alloc(u8, try decoder.calcSizeForSlice(image.data));
    try decoder.decode(data, image.data);
    var iw: c_int = 0;
    var ih: c_int = 0;
    var comp: c_int = 0;
    const length: c_int = @intCast(data.len);
    try testing.expect(stb.stbi_info_from_memory(data.ptr, length, &iw, &ih, &comp) != 0);
    try testing.expectEqual(1568, iw);
    try testing.expectEqual(20, ih);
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

test "read image: refuses PNG header exceeding DECODE_BYTES_MAX before decoding" {
    // Minimal PNG signature + IHDR chunk declaring 8192 x 8192 RGBA (256 MiB decoded).
    var header = [_]u8{
        0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d, // IHDR length = 13
        'I',  'H',  'D',  'R',
        0x00, 0x00, 0x20, 0x00, // width = 8192
        0x00, 0x00, 0x20, 0x00, // height = 8192
        8, // bit depth
        6, // color type RGBA
        0, 0, 0, // compression, filter, interlace
        0, 0, 0, 0, // CRC placeholder (stbi_info only reads IHDR fields)
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(
        @as(?[]u8, null),
        try image_shrink.shrink(arena_state.allocator(), &header),
    );
}

test "read image: convert_all handles multi-image codemode result and legacy read refusal" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    // 1. Multi-image codemode result passes through directly preserving order and labels.
    const imgs = [_]types.Image{
        .{ .media_type = "image/png", .data = "AAAA", .label = "REF" },
        .{ .media_type = "image/png", .data = "BBBB", .label = "ACTUAL" },
    };
    var cm_res: tools_module.Result = .{
        .text = "Attached images (in order): [1] REF · [2] ACTUAL",
        .images = &imgs,
    };
    const out = try convert_all(arena, testing.io, &cm_res);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("REF", out[0].label);
    try testing.expectEqualStrings("ACTUAL", out[1].label);

    // 2. Legacy read refusal converts to a 1-element slice with empty label.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.png", .data = PNG_HEAD });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "shot.png", arena);
    var legacy = try refusal(arena, path, PNG_HEAD.len);
    const out_legacy = try convert_all(arena, testing.io, &legacy);
    try testing.expectEqual(@as(usize, 1), out_legacy.len);
    try testing.expectEqualStrings("image/png", out_legacy[0].media_type);
    try testing.expectEqualStrings("", out_legacy[0].label);
    try testing.expect(!legacy.is_error);
}
