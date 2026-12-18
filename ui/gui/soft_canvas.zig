//! A CPU paint backend: `paint.paint` draws a frame into an RGBA image with no window and no
//! GPU. The scene catalog (tools/render_scenes.zig) renders its golden images with it, so two
//! runs on one platform give equal bytes. Blending is integer source-over on an opaque canvas.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const font = @import("font.zig");
const paint = @import("paint.zig");
const png = @import("png.zig");

const SoftCanvas = @This();
const PixelRect = paint.PixelRect;
const Rgba = ymui.command.Rgba;

picture: png.Image,
/// The atlas of the paint call that draws on this canvas. The canvas is a local of that call
/// and never outlives the atlas; `image` reads the pixels the paint uploaded before it.
atlas: *const font.Atlas,
clip_rect: ?PixelRect = null,

pub const Error = error{};
pub const InitError = error{ OutOfMemory, TooLarge };

/// A canvas of `width` x `height` physical pixels filled with `background` (opaque).
pub fn init(
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    atlas: *const font.Atlas,
    background: Rgba,
) InitError!SoftCanvas {
    var picture: png.Image = try .init(gpa, width, height);
    errdefer picture.deinit(gpa);
    const pixel: [4]u8 = .{ background.r, background.g, background.b, 255 };
    var index: usize = 0;
    while (index < picture.pixels.len) : (index += 4) picture.pixels[index..][0..4].* = pixel;
    return .{ .picture = picture, .atlas = atlas };
}

pub fn deinit(canvas: *SoftCanvas, gpa: std.mem.Allocator) void {
    canvas.picture.deinit(gpa);
    canvas.* = undefined;
}

pub fn fill(canvas: *SoftCanvas, rect: PixelRect, color: Rgba) Error!void {
    if (color.a == 0) return;
    const visible = canvas.clipped(rect);
    if (visible.is_empty()) return;
    var y = visible.y;
    while (y < visible.y + visible.height) : (y += 1) {
        var x = visible.x;
        while (x < visible.x + visible.width) : (x += 1) {
            blend(canvas.pixel_at(x, y), color.r, color.g, color.b, color.a);
        }
    }
}

pub fn clip(canvas: *SoftCanvas, rect: ?PixelRect) Error!void {
    canvas.clip_rect = rect;
}

pub fn flush(_: *SoftCanvas) Error!void {}

/// The canvas reads the atlas at each `image` call, so an upload has nothing to copy.
pub fn upload(_: *SoftCanvas, _: *const font.Atlas, _: font.Area) Error!void {}

/// An atlas area scaled to `target` (nearest sample): coverage tinted by `color`, or the
/// straight RGBA of a color glyph with the alpha of `color`.
pub fn image(canvas: *SoftCanvas, area: font.Area, target: PixelRect, color: Rgba) Error!void {
    if (area.is_empty() or color.a == 0) return;
    const visible = canvas.clipped(target);
    if (visible.is_empty()) return;
    const atlas = canvas.atlas;
    var y = visible.y;
    while (y < visible.y + visible.height) : (y += 1) {
        const row: u32 = @intCast(y - target.y);
        const source_y = area.y + row * area.height / @as(u32, @intCast(target.height));
        var x = visible.x;
        while (x < visible.x + visible.width) : (x += 1) {
            const column: u32 = @intCast(x - target.x);
            const source_x = area.x + column * area.width / @as(u32, @intCast(target.width));
            const destination = canvas.pixel_at(x, y);
            switch (area.kind) {
                .alpha => {
                    const page = atlas.pages[area.page];
                    const offset = @as(usize, source_y) * font.ATLAS_SIDE + source_x;
                    if (offset >= page.len) continue;
                    const alpha = mul_255(color.a, page[offset]);
                    blend(destination, color.r, color.g, color.b, alpha);
                },
                .color => {
                    const pixels = atlas.color_pixels orelse return;
                    const offset = (@as(usize, source_y) * font.COLOR_ATLAS_SIDE + source_x) * 4;
                    if (offset + 4 > pixels.len) continue;
                    const source = pixels[offset..][0..4];
                    const alpha = mul_255(color.a, source[3]);
                    blend(destination, source[0], source[1], source[2], alpha);
                },
            }
        }
    }
}

fn clipped(canvas: *const SoftCanvas, rect: PixelRect) PixelRect {
    const bounds: PixelRect = .{
        .x = 0,
        .y = 0,
        .width = @intCast(canvas.picture.width),
        .height = @intCast(canvas.picture.height),
    };
    const inside = rect.intersect(bounds);
    return if (canvas.clip_rect) |clip_rect| inside.intersect(clip_rect) else inside;
}

fn pixel_at(canvas: *SoftCanvas, x: i32, y: i32) *[4]u8 {
    assert(x >= 0 and y >= 0);
    return canvas.picture.pixel(@intCast(x), @intCast(y));
}

fn mul_255(a: u8, b: u8) u8 {
    return @intCast(@divFloor(@as(u32, a) * b + 127, 255));
}

fn blend(destination: *[4]u8, r: u8, g: u8, b: u8, alpha: u8) void {
    if (alpha == 0) return;
    const keep: u32 = 255 - @as(u32, alpha);
    const source = [3]u8{ r, g, b };
    for (destination[0..3], source) |*channel, value| {
        const mixed = @as(u32, value) * alpha + @as(u32, channel.*) * keep + 127;
        channel.* = @intCast(@divFloor(mixed, 255));
    }
    destination[3] = 255;
}

test "soft canvas fills, clips and blends with integer source-over" {
    const gpa = std.testing.allocator;
    var atlas: font.Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    var canvas: SoftCanvas = try .init(gpa, 4, 2, &atlas, .{ .r = 0, .g = 0, .b = 0, .a = 255 });
    defer canvas.deinit(gpa);
    try canvas.clip(.{ .x = 0, .y = 0, .width = 2, .height = 2 });
    try canvas.fill(.{ .x = -5, .y = -5, .width = 50, .height = 50 }, .{ .r = 255, .a = 255 });
    try canvas.clip(null);
    try canvas.fill(.{ .x = 1, .y = 0, .width = 2, .height = 1 }, .{ .g = 255, .a = 128 });
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, canvas.picture.pixel(0, 0));
    try std.testing.expectEqualSlices(u8, &.{ 127, 128, 0, 255 }, canvas.picture.pixel(1, 0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 128, 0, 255 }, canvas.picture.pixel(2, 0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, canvas.picture.pixel(3, 1));
}

test "soft canvas draws atlas coverage scaled to the target" {
    const gpa = std.testing.allocator;
    var atlas: font.Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    atlas.pages[0][0] = 255;
    atlas.pages[0][1] = 0;
    var canvas: SoftCanvas = try .init(gpa, 4, 1, &atlas, .{ .a = 255 });
    defer canvas.deinit(gpa);
    const area: font.Area = .{ .x = 0, .y = 0, .width = 2, .height = 1 };
    try canvas.image(area, .{ .x = 0, .y = 0, .width = 4, .height = 1 }, .{ .b = 255, .a = 255 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, canvas.picture.pixel(1, 0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, canvas.picture.pixel(2, 0));
}
