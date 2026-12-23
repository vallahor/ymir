//! The images of a prompt that is not sent: the composer shows them as `[Image #N]`, and the
//! prompt takes them along when it is sent, queued, taken back or recalled.
const std = @import("std");
const ymir_client = @import("ymir_client");
const image_shrink = @import("image_shrink");
const graphics = @import("graphics.zig");

const prompt_image = ymir_client.prompt_image;
const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const Attachments = @This();

pub const NAME_BYTES_MAX = 128;

pub const Item = struct {
    /// Safe to print (`graphics.safe_name`).
    name: []u8,
    mime: prompt_image.Mime,
    base64: []u8,
    /// The size of the decoded data.
    bytes: u32,
    size: prompt_image.Size,

    fn deinit(item: Item, gpa: Allocator) void {
        gpa.free(item.name);
        gpa.free(item.base64);
    }
};

buffer: [prompt_image.COUNT_MAX]Item = undefined,
count: u8 = 0,

pub fn items(attachments: *const Attachments) []const Item {
    return attachments.buffer[0..attachments.count];
}

pub fn clear(attachments: *Attachments, gpa: Allocator) void {
    for (attachments.items()) |item| item.deinit(gpa);
    attachments.count = 0;
}

pub fn remove_last(attachments: *Attachments, gpa: Allocator) void {
    if (attachments.count == 0) return;
    attachments.count -= 1;
    attachments.buffer[attachments.count].deinit(gpa);
}

/// Adds the image of a file or of the clipboard; one that is too large is made smaller.
pub fn add(
    attachments: *Attachments,
    gpa: Allocator,
    name: []const u8,
    data: []const u8,
) prompt_image.Error!void {
    if (attachments.count == prompt_image.COUNT_MAX) return error.TooMany;
    var used: usize = 0;
    for (attachments.items()) |item| used += item.bytes;
    const budget = @as(usize, prompt_image.PROMPT_BYTES_MAX) -| used;
    const fitted = try image_shrink.fit_prompt(gpa, data, budget);
    defer gpa.free(fitted.bytes);
    const encoder = std.base64.standard.Encoder;
    const base64 = try gpa.alloc(u8, encoder.calcSize(fitted.bytes.len));
    errdefer gpa.free(base64);
    _ = encoder.encode(base64, fitted.bytes);
    try attachments.append(gpa, name, fitted.mime, base64, fitted.bytes);
}

/// Adds an image that was sent before. The server took it, so its size is not checked again.
pub fn restore(
    attachments: *Attachments,
    gpa: Allocator,
    name: []const u8,
    base64: []const u8,
) prompt_image.Error!void {
    if (attachments.count == prompt_image.COUNT_MAX) return error.TooMany;
    const decoder = std.base64.standard.Decoder;
    const length = decoder.calcSizeForSlice(base64) catch return error.NotImage;
    const data = try gpa.alloc(u8, length);
    defer gpa.free(data);
    decoder.decode(data, base64) catch return error.NotImage;
    const mime = prompt_image.Mime.sniff(data) orelse return error.NotImage;
    const copy = try gpa.dupe(u8, base64);
    errdefer gpa.free(copy);
    try attachments.append(gpa, name, mime, copy, data);
}

fn append(
    attachments: *Attachments,
    gpa: Allocator,
    name: []const u8,
    mime: prompt_image.Mime,
    base64: []u8,
    data: []const u8,
) Allocator.Error!void {
    var buffer: [NAME_BYTES_MAX]u8 = undefined;
    attachments.buffer[attachments.count] = .{
        .name = try gpa.dupe(u8, graphics.safe_name(&buffer, name)),
        .mime = mime,
        .base64 = base64,
        .bytes = @intCast(data.len),
        .size = prompt_image.pixel_size(data) orelse .{ .w = 0, .h = 0 },
    };
    attachments.count += 1;
}

/// The images as the wire takes them; they point into the attachments.
pub fn wire_images(
    attachments: *const Attachments,
    arena: Allocator,
) Allocator.Error![]const wire.Image {
    const images = try arena.alloc(wire.Image, attachments.count);
    for (images, attachments.items()) |*image, item| {
        image.* = .{ .mime_type = item.mime.name(), .base64 = item.base64, .name = item.name };
    }
    return images;
}
