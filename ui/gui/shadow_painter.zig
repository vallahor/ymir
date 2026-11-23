//! Draw one analytic toast shadow on SDL's Metal or software renderer.
const builtin = @import("builtin");
const c = @import("sdl");
const ymui = @import("ymui");
const Rect = @import("paint.zig").PixelRect;
const Shape = @import("toast_shadow.zig").Shape;
const Painter = @This();
const Rgba = ymui.command.Rgba;

// One pipeline per attachment format, and one reusable mask on renderers without the shader.
pipelines: [2]?*anyopaque = @splat(null),
mask: ?*c.SDL_Texture = null,
mask_width: i32 = 0,
mask_height: i32 = 0,

extern fn ym_toast_pipeline(*anyopaque, [*:0]const u8, bool) ?*anyopaque;
extern fn ym_toast_pipeline_release(*anyopaque) void;
extern fn ym_toast_draw(*anyopaque, *anyopaque, *const [4]u32, *const [12]f32) void;

pub fn deinit(painter: *Painter) void {
    if (builtin.os.tag == .macos) {
        for (painter.pipelines) |pipeline| if (pipeline) |value| ym_toast_pipeline_release(value);
    }
    if (painter.mask) |mask| c.SDL_DestroyTexture(mask);
    painter.* = undefined;
}

/// The painter uses a full viewport at scale 1. Replay already clips to its dirty region.
pub fn draw(
    painter: *Painter,
    renderer: *c.SDL_Renderer,
    shape: Shape,
    rect: Rect,
    ink: Rgba,
) bool {
    var width: c_int = 0;
    var height: c_int = 0;
    if (!c.SDL_GetCurrentRenderOutputSize(renderer, &width, &height)) return false;
    var hit = rect.intersect(.{ .x = 0, .y = 0, .width = width, .height = height });
    if (c.SDL_RenderClipEnabled(renderer)) {
        var clip: c.SDL_Rect = undefined;
        if (!c.SDL_GetRenderClipRect(renderer, &clip)) return false;
        hit = hit.intersect(.{ .x = clip.x, .y = clip.y, .width = clip.w, .height = clip.h });
    }
    if (hit.is_empty()) return true;
    // Finish queued draws before a native draw or a change to the shared mask. SDL's
    // Metal getters can also flush but do not report a failure from that flush.
    if (!c.SDL_FlushRenderer(renderer)) return false;
    if (builtin.os.tag == .macos) {
        if (c.SDL_GetRenderMetalLayer(renderer)) |layer|
            return painter.metal(renderer, layer, shape, hit, ink);
    }
    return painter.software(renderer, shape, hit, ink);
}

fn metal(
    painter: *Painter,
    renderer: *c.SDL_Renderer,
    layer: *anyopaque,
    shape: Shape,
    hit: Rect,
    ink: Rgba,
) bool {
    // Cached targets in window.zig are RGBA8; the backbuffer's format comes from the layer.
    const texture_target = c.SDL_GetRenderTarget(renderer) != null;
    const slot = &painter.pipelines[@intFromBool(texture_target)];
    if (slot.* == null) {
        slot.* = ym_toast_pipeline(layer, @embedFile("toast_shadow.metal"), texture_target);
    }
    const pipeline = slot.* orelse return c.SDL_SetError("cannot load the toast shader");
    const encoder = c.SDL_GetRenderMetalCommandEncoder(renderer) orelse return false;
    const rect: [4]u32 = .{
        @intCast(hit.x), @intCast(hit.y), @intCast(hit.width), @intCast(hit.height),
    };
    const uniforms: [12]f32 = .{
        shape.center_x,       shape.center_y,       shape.half_width,     shape.half_height,
        shape.radius,         shape.sigma,          0,                    0,
        @floatFromInt(ink.r), @floatFromInt(ink.g), @floatFromInt(ink.b), @floatFromInt(ink.a),
    };
    ym_toast_draw(encoder, pipeline, &rect, &uniforms);
    return true;
}

fn software(painter: *Painter, renderer: *c.SDL_Renderer, shape: Shape, hit: Rect, ink: Rgba) bool {
    const mask = painter.ensure_mask(renderer, hit.width, hit.height) orelse return false;
    const area: c.SDL_Rect = .{ .x = 0, .y = 0, .w = hit.width, .h = hit.height };
    var pixels: ?*anyopaque = null;
    var pitch: c_int = 0;
    if (!c.SDL_LockTexture(mask, &area, &pixels, &pitch)) return false;
    const bytes: [*]u8 = @ptrCast(pixels.?);
    const width: usize = @intCast(hit.width);
    const stride: usize = @intCast(pitch);
    const x0 = @as(f32, @floatFromInt(hit.x)) + 0.5;
    const y0 = @as(f32, @floatFromInt(hit.y)) + 0.5;
    for (0..@intCast(hit.height)) |row| {
        const out = bytes[row * stride ..][0 .. width * 4];
        const y = y0 + @as(f32, @floatFromInt(row));
        for (0..width) |column| {
            const x = x0 + @as(f32, @floatFromInt(column));
            out[column * 4 ..][0..4].* = .{ ink.r, ink.g, ink.b, shape.alpha(x, y, ink.a) };
        }
    }
    c.SDL_UnlockTexture(mask);
    const source: c.SDL_FRect = .{
        .x = 0,
        .y = 0,
        .w = @floatFromInt(width),
        .h = @floatFromInt(hit.height),
    };
    const target: c.SDL_FRect = .{
        .x = @floatFromInt(hit.x),
        .y = @floatFromInt(hit.y),
        .w = source.w,
        .h = source.h,
    };
    return c.SDL_RenderTexture(renderer, mask, &source, &target);
}

fn ensure_mask(
    painter: *Painter,
    renderer: *c.SDL_Renderer,
    width: i32,
    height: i32,
) ?*c.SDL_Texture {
    if (painter.mask) |existing| {
        if (width <= painter.mask_width and height <= painter.mask_height) return existing;
    }
    const next = c.SDL_CreateTexture(
        renderer,
        c.SDL_PIXELFORMAT_RGBA32,
        c.SDL_TEXTUREACCESS_STREAMING,
        @max(width, painter.mask_width),
        @max(height, painter.mask_height),
    ) orelse return null;
    if (!c.SDL_SetTextureBlendMode(next, c.SDL_BLENDMODE_BLEND) or
        !c.SDL_SetTextureScaleMode(next, c.SDL_SCALEMODE_NEAREST))
    {
        c.SDL_DestroyTexture(next);
        return null;
    }
    if (painter.mask) |old| c.SDL_DestroyTexture(old);
    painter.mask = next;
    painter.mask_width = @max(width, painter.mask_width);
    painter.mask_height = @max(height, painter.mask_height);
    return next;
}
