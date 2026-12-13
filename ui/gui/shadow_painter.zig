//! Draw analytic toast shadows from masks kept across frames. A mask holds the coverage of
//! one shape over its bounds, so a shadow that keeps its shape is one texture draw: no
//! renderer flush and no upload. SDL itself flushes before it locks a mask that a queued
//! draw still reads, which happens only with more distinct shapes in a frame than slots.
const std = @import("std");
const c = @import("sdl");
const ymui = @import("ymui");
const gpu_shapes = @import("gpu_shapes.zig");
const Rect = @import("paint.zig").PixelRect;
const Shape = @import("toast_shadow.zig").Shape;
const Painter = @This();
const Rgba = ymui.command.Rgba;

/// The distinct shadows a frame can draw before a mask is filled again.
pub const MASK_COUNT_MAX = 8;
/// The largest mask side, in physical pixels; SDL renderers take at least this.
const MASK_SIDE_MAX = 8192;

/// Encodes an analytic Gaussian box shadow for the GPU SDF fragment shader.
/// The geometry and blur sigma match `Shape.alpha` so GPU and software paths stay aligned.
pub fn gpu_cmd(shape: Shape, ink: Rgba) gpu_shapes.Cmd {
    const rect: gpu_shapes.RectF = .{
        .x = shape.center_x - shape.half_width,
        .y = shape.center_y - shape.half_height,
        .width = 2.0 * shape.half_width,
        .height = 2.0 * shape.half_height,
    };
    const r = shape.radius;
    return gpu_shapes.rect_cmd(rect, .{ r, r, r, r })
        .with_shadow(ink, shape.sigma, .{ 0, 0 }, 0, false);
}

const Key = struct { shape: Shape, ink: Rgba, area: Rect };

const Mask = struct {
    texture: ?*c.SDL_Texture = null,
    width: i32 = 0,
    height: i32 = 0,
    key: ?Key = null,
    /// The draw count at the last use; the slot with the lowest count is filled next.
    used: u64 = 0,
};

pub const Drawn = enum {
    /// The shadow is outside the output or the clip.
    hidden,
    /// The mask of the same shadow drew it.
    reused,
    /// The mask was filled for this shadow first; `bytes` were uploaded.
    uploaded,
};

pub const Result = struct { drawn: Drawn, bytes: u64 = 0 };

masks: [MASK_COUNT_MAX]Mask = @splat(.{}),
draws: u64 = 0,

pub fn clear(painter: *Painter) void {
    for (&painter.masks) |*mask| {
        if (mask.texture) |texture| c.SDL_DestroyTexture(texture);
        mask.* = .{};
    }
}

pub fn deinit(painter: *Painter) void {
    painter.clear();
    painter.* = undefined;
}
/// The painter uses a full viewport at scale 1. Replay already clips to its dirty region.
/// Null when an SDL call fails.
pub fn draw(
    painter: *Painter,
    renderer: *c.SDL_Renderer,
    shape: Shape,
    rect: Rect,
    ink: Rgba,
) ?Result {
    var width: c_int = 0;
    var height: c_int = 0;
    if (!c.SDL_GetCurrentRenderOutputSize(renderer, &width, &height)) return null;
    const output: Rect = .{ .x = 0, .y = 0, .width = width, .height = height };
    var hit = rect.intersect(output);
    if (c.SDL_RenderClipEnabled(renderer)) {
        var clip: c.SDL_Rect = undefined;
        if (!c.SDL_GetRenderClipRect(renderer, &clip)) return null;
        hit = hit.intersect(.{ .x = clip.x, .y = clip.y, .width = clip.w, .height = clip.h });
    }
    // The mask covers the visible bounds, so a later clip or dirty region reuses it.
    const area = shape.bounds().intersect(output);
    hit = hit.intersect(area);
    if (hit.is_empty()) return .{ .drawn = .hidden };
    if (area.width > MASK_SIDE_MAX or area.height > MASK_SIDE_MAX) {
        _ = c.SDL_SetError("toast shadow mask too large");
        return null;
    }
    painter.draws += 1;
    const key: Key = .{ .shape = shape, .ink = ink, .area = area };
    var result: Result = .{ .drawn = .reused };
    const mask = painter.find(key) orelse blk: {
        const slot = painter.oldest();
        if (!ensure_texture(slot, renderer, area.width, area.height)) return null;
        slot.key = null;
        if (!fill(slot.texture.?, shape, area, ink)) return null;
        slot.key = key;
        const pixels: u64 = @intCast(area.width * area.height);
        result = .{ .drawn = .uploaded, .bytes = pixels * 4 };
        break :blk slot;
    };
    mask.used = painter.draws;
    const source: c.SDL_FRect = .{
        .x = @floatFromInt(hit.x - area.x),
        .y = @floatFromInt(hit.y - area.y),
        .w = @floatFromInt(hit.width),
        .h = @floatFromInt(hit.height),
    };
    const target: c.SDL_FRect = .{
        .x = @floatFromInt(hit.x),
        .y = @floatFromInt(hit.y),
        .w = source.w,
        .h = source.h,
    };
    if (!c.SDL_RenderTexture(renderer, mask.texture.?, &source, &target)) return null;
    return result;
}

fn find(painter: *Painter, key: Key) ?*Mask {
    for (&painter.masks) |*mask| {
        const held = mask.key orelse continue;
        if (std.meta.eql(held, key)) return mask;
    }
    return null;
}

fn oldest(painter: *Painter) *Mask {
    var best = &painter.masks[0];
    for (painter.masks[1..]) |*mask| {
        if (mask.used < best.used) best = mask;
    }
    return best;
}

/// The coverage of `shape` at the center of each physical pixel of `area`.
fn fill(texture: *c.SDL_Texture, shape: Shape, area: Rect, ink: Rgba) bool {
    const region: c.SDL_Rect = .{ .x = 0, .y = 0, .w = area.width, .h = area.height };
    var pixels: ?*anyopaque = null;
    var pitch: c_int = 0;
    if (!c.SDL_LockTexture(texture, &region, &pixels, &pitch)) return false;
    const bytes: [*]u8 = @ptrCast(pixels.?);
    const width: usize = @intCast(area.width);
    const stride: usize = @intCast(pitch);
    const x0 = @as(f32, @floatFromInt(area.x)) + 0.5;
    const y0 = @as(f32, @floatFromInt(area.y)) + 0.5;
    for (0..@intCast(area.height)) |row| {
        const out = bytes[row * stride ..][0 .. width * 4];
        const y = y0 + @as(f32, @floatFromInt(row));
        for (0..width) |column| {
            const x = x0 + @as(f32, @floatFromInt(column));
            out[column * 4 ..][0..4].* = .{ ink.r, ink.g, ink.b, shape.alpha(x, y, ink.a) };
        }
    }
    c.SDL_UnlockTexture(texture);
    return true;
}

fn ensure_texture(mask: *Mask, renderer: *c.SDL_Renderer, width: i32, height: i32) bool {
    if (mask.texture != null and width <= mask.width and height <= mask.height) return true;
    const next_width = @max(width, mask.width);
    const next_height = @max(height, mask.height);
    const next = c.SDL_CreateTexture(
        renderer,
        c.SDL_PIXELFORMAT_RGBA32,
        c.SDL_TEXTUREACCESS_STREAMING,
        next_width,
        next_height,
    ) orelse return false;
    if (!c.SDL_SetTextureBlendMode(next, c.SDL_BLENDMODE_BLEND) or
        !c.SDL_SetTextureScaleMode(next, c.SDL_SCALEMODE_NEAREST))
    {
        c.SDL_DestroyTexture(next);
        return false;
    }
    if (mask.texture) |old| c.SDL_DestroyTexture(old);
    mask.* = .{ .texture = next, .width = next_width, .height = next_height };
    return true;
}
