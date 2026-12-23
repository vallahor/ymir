//! A prompt that outlives its request or crosses to the agent thread.

const OwnedInput = @This();

const std = @import("std");
const protocol = @import("../wire/protocol.zig");

bytes: []u8,
input: protocol.Input,

pub fn init(gpa: std.mem.Allocator, input: protocol.Input) error{OutOfMemory}!OwnedInput {
    var size = input.text.len;
    for (input.images) |image| {
        size += image.mime_type.len + image.base64.len + image.name.len;
    }
    const bytes = try gpa.alloc(u8, size);
    errdefer gpa.free(bytes);
    const images = try gpa.alloc(protocol.Image, input.images.len);
    var rest = bytes;
    const text = copy(&rest, input.text);
    for (images, input.images) |*out, image| {
        const mime = copy(&rest, image.mime_type);
        const base64 = copy(&rest, image.base64);
        out.* = .{ .mime_type = mime, .base64 = base64, .name = copy(&rest, image.name) };
    }
    std.debug.assert(rest.len == 0);
    return .{ .bytes = bytes, .input = .{ .text = text, .images = images } };
}

pub fn deinit(owned: *OwnedInput, gpa: std.mem.Allocator) void {
    gpa.free(owned.input.images);
    gpa.free(owned.bytes);
    owned.* = undefined;
}

fn copy(rest: *[]u8, source: []const u8) []const u8 {
    const dest = rest.*[0..source.len];
    @memcpy(dest, source);
    rest.* = rest.*[source.len..];
    return dest;
}
