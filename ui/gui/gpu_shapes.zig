//! GPU signed-distance shape pipeline and premultiplied fade-layer resources on SDL3.
//!
//! When the SDL renderer uses the `"gpu"` driver with Metal shading language support, shapes
//! upload to a storage buffer (skipping byte-equal frames) and draw as single quads with a
//! custom fragment shader (`sdf.metal`). On software or non-MSL renderers, initialization
//! reports `.unavailable` so callers fall back to the 2D paint path without error.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("sdl");
const ymui = @import("ymui");
const paint = @import("paint.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.gpu_shapes);
const Rgba = ymui.command.Rgba;
const PixelRect = paint.PixelRect;

pub const SDF_MSL = @embedFile("sdf.metal");
pub const INITIAL_CAPACITY: usize = 256;
pub const PILL_RADIUS: u8 = 255;
pub const AA_MARGIN: f32 = 1.0;

pub const Status = enum {
    unavailable,
    ready,
};

pub const Op = enum(u8) {
    shape = 0,
    shadow = 1,
    image = 2,
    child = 3,
};

pub const ShapeKind = enum(u8) {
    rect = 0,
    circle = 1,
    ring = 2,
    arc = 3,
    capsule = 4,
    triangle = 5,
    diamond = 6,
    group = 7,
};

pub const FillKind = enum(u8) {
    none = 0,
    solid = 1,
    linear = 2,
    radial = 3,
};

pub const StrokePlace = enum(u2) {
    inside = 0,
    center = 1,
    outside = 2,
};

pub const Combine = enum(u2) {
    @"union" = 0,
    smooth = 1,
    subtract = 2,
    intersect = 3,
};

pub const Flags = bitpack struct(u8) {
    inset: bool = false,
    stroke_place: StrokePlace = .inside,
    dashed: bool = false,
    combine: Combine = .@"union",
    _reserved: u2 = 0,
};

pub const RectF = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,

    pub fn from_pixels(rect: PixelRect) RectF {
        return .{
            .x = @floatFromInt(rect.x),
            .y = @floatFromInt(rect.y),
            .width = @floatFromInt(rect.width),
            .height = @floatFromInt(rect.height),
        };
    }

    pub fn expand(rect: RectF, margin: f32) RectF {
        return .{
            .x = rect.x - margin,
            .y = rect.y - margin,
            .width = rect.width + 2.0 * margin,
            .height = rect.height + 2.0 * margin,
        };
    }

    pub fn to_pixel_bounds(rect: RectF) PixelRect {
        if (rect.width <= 0 or rect.height <= 0) {
            return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        }
        const left: i32 = @intFromFloat(@floor(rect.x));
        const top: i32 = @intFromFloat(@floor(rect.y));
        const right: i32 = @intFromFloat(@ceil(rect.x + rect.width));
        const bottom: i32 = @intFromFloat(@ceil(rect.y + rect.height));
        return .{
            .x = left,
            .y = top,
            .width = @max(right - left, 0),
            .height = @max(bottom - top, 0),
        };
    }
};

/// Mirrors `struct Cmd` in `sdf.metal`: 80 bytes, 16-byte aligned, no implicit padding.
pub const Cmd = extern struct {
    geo: [4]f32 align(16) = .{ 0, 0, 0, 0 },
    ext: [4]f32 = .{ 0, 0, 0, 0 },
    aux: [4]f32 = .{ 0, 0, 0, 0 },
    c0: u32 = 0,
    c1: u32 = 0,
    stroke: f32 = 0,
    blur: f32 = 0,
    param: f32 = 0,
    radii: [4]u8 = .{ 0, 0, 0, 0 },
    op: Op = .shape,
    shape: ShapeKind = .rect,
    fill: FillKind = .none,
    flags: Flags = .{},
    first: u16 = 0,
    count: u16 = 0,

    pub fn with_fill(
        cmd: Cmd,
        color: Rgba,
        stroke_width: f32,
        stroke_color: Rgba,
        place: StrokePlace,
        dash_on: f32,
        dash_off: f32,
    ) Cmd {
        var out = cmd;
        out.op = .shape;
        out.c0 = pack_rgba(color);
        out.c1 = pack_rgba(stroke_color);
        out.stroke = @max(stroke_width, 0);
        out.fill = if (color.a > 0) .solid else .none;
        out.flags.inset = false;
        out.flags.stroke_place = place;
        out.flags.dashed = false;
        if (dash_on > 0 and out.shape == .rect) {
            out.flags.dashed = true;
            out.param = dash_on;
            out.ext[0] = @max(dash_off, 0);
        }
        return out;
    }

    pub fn with_linear_gradient(
        cmd: Cmd,
        c0: Rgba,
        c1: Rgba,
        from: [2]f32,
        to: [2]f32,
    ) Cmd {
        var out = cmd;
        out.op = .shape;
        out.fill = .linear;
        out.c0 = pack_rgba(c0);
        out.c1 = pack_rgba(c1);
        out.stroke = 0;
        out.aux = .{ from[0], from[1], to[0], to[1] };
        out.flags.dashed = false;
        return out;
    }

    pub fn with_radial_gradient(
        cmd: Cmd,
        c0: Rgba,
        c1: Rgba,
        center: [2]f32,
        radius: f32,
    ) Cmd {
        var out = cmd;
        out.op = .shape;
        out.fill = .radial;
        out.c0 = pack_rgba(c0);
        out.c1 = pack_rgba(c1);
        out.stroke = 0;
        out.aux = .{ center[0], center[1], @max(radius, 0), 0 };
        out.flags.dashed = false;
        return out;
    }

    pub fn with_shadow(
        cmd: Cmd,
        color: Rgba,
        blur_sigma: f32,
        offset: [2]f32,
        spread: f32,
        inset: bool,
    ) Cmd {
        var out = cmd;
        out.op = .shadow;
        out.fill = .none;
        out.c0 = pack_rgba(color);
        out.c1 = 0;
        out.stroke = 0;
        out.blur = @max(blur_sigma, 0);
        out.aux = .{ offset[0], offset[1], spread, 0 };
        out.flags.inset = inset;
        out.flags.dashed = false;
        return out;
    }

    pub fn as_child(cmd: Cmd, combine: Combine, smooth: f32) Cmd {
        var out = cmd;
        out.op = .child;
        out.blur = @max(smooth, 0);
        out.flags.combine = combine;
        return out;
    }

    pub fn shape_bounds(cmd: Cmd) RectF {
        return switch (cmd.shape) {
            .rect, .diamond, .group => .{
                .x = cmd.geo[0],
                .y = cmd.geo[1],
                .width = cmd.geo[2],
                .height = cmd.geo[3],
            },
            .circle => .{
                .x = cmd.geo[0] - cmd.geo[2],
                .y = cmd.geo[1] - cmd.geo[2],
                .width = 2.0 * cmd.geo[2],
                .height = 2.0 * cmd.geo[2],
            },
            .ring, .arc => blk: {
                const r = cmd.geo[2] + cmd.geo[3] * 0.5;
                break :blk .{
                    .x = cmd.geo[0] - r,
                    .y = cmd.geo[1] - r,
                    .width = 2.0 * r,
                    .height = 2.0 * r,
                };
            },
            .capsule => blk: {
                const r = cmd.param;
                const x0 = @min(cmd.geo[0], cmd.geo[2]) - r;
                const y0 = @min(cmd.geo[1], cmd.geo[3]) - r;
                const x1 = @max(cmd.geo[0], cmd.geo[2]) + r;
                const y1 = @max(cmd.geo[1], cmd.geo[3]) + r;
                break :blk .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
            },
            .triangle => blk: {
                const x0 = @min(cmd.geo[0], @min(cmd.geo[2], cmd.ext[0]));
                const y0 = @min(cmd.geo[1], @min(cmd.geo[3], cmd.ext[1]));
                const x1 = @max(cmd.geo[0], @max(cmd.geo[2], cmd.ext[0]));
                const y1 = @max(cmd.geo[1], @max(cmd.geo[3], cmd.ext[1]));
                break :blk .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
            },
        };
    }

    pub fn bounds(cmd: Cmd) PixelRect {
        const base = cmd.shape_bounds();
        const expanded = switch (cmd.op) {
            .shape => blk: {
                const outset: f32 = if (cmd.stroke > 0) switch (cmd.flags.stroke_place) {
                    .inside => 0,
                    .center => cmd.stroke * 0.5,
                    .outside => cmd.stroke,
                } else 0;
                break :blk base.expand(outset + AA_MARGIN);
            },
            .shadow => blk: {
                if (cmd.flags.inset) break :blk base.expand(AA_MARGIN);
                const moved: RectF = .{
                    .x = base.x + cmd.aux[0],
                    .y = base.y + cmd.aux[1],
                    .width = base.width,
                    .height = base.height,
                };
                break :blk moved.expand(cmd.aux[2] + 3.0 * cmd.blur + AA_MARGIN);
            },
            .image => base.expand(AA_MARGIN),
            .child => base,
        };
        return expanded.to_pixel_bounds();
    }

    pub fn eql_bytes(a: []const Cmd, b: []const Cmd) bool {
        if (a.len != b.len) return false;
        if (a.len == 0) return true;
        return std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
    }
};

comptime {
    assert(@sizeOf(Flags) == 1);
    assert(@sizeOf(Cmd) == 80);
    assert(@alignOf(Cmd) == 16);
    assert(@offsetOf(Cmd, "geo") == 0);
    assert(@offsetOf(Cmd, "ext") == 16);
    assert(@offsetOf(Cmd, "aux") == 32);
    assert(@offsetOf(Cmd, "c0") == 48);
    assert(@offsetOf(Cmd, "c1") == 52);
    assert(@offsetOf(Cmd, "stroke") == 56);
    assert(@offsetOf(Cmd, "blur") == 60);
    assert(@offsetOf(Cmd, "param") == 64);
    assert(@offsetOf(Cmd, "radii") == 68);
    assert(@offsetOf(Cmd, "op") == 72);
    assert(@offsetOf(Cmd, "shape") == 73);
    assert(@offsetOf(Cmd, "fill") == 74);
    assert(@offsetOf(Cmd, "flags") == 75);
    assert(@offsetOf(Cmd, "first") == 76);
    assert(@offsetOf(Cmd, "count") == 78);
}

pub fn pack_rgba(color: Rgba) u32 {
    return @as(u32, color.r) |
        (@as(u32, color.g) << 8) |
        (@as(u32, color.b) << 16) |
        (@as(u32, color.a) << 24);
}

pub fn encode_radius(radius: f32) u8 {
    if (!std.math.isFinite(radius) or radius <= 0) return 0;
    if (radius >= @as(f32, PILL_RADIUS)) return PILL_RADIUS;
    return @intFromFloat(std.math.clamp(@round(radius), 0, @as(f32, PILL_RADIUS - 1)));
}

pub fn encode_radii(radii: [4]f32) [4]u8 {
    return .{
        encode_radius(radii[0]),
        encode_radius(radii[1]),
        encode_radius(radii[2]),
        encode_radius(radii[3]),
    };
}

pub fn rect_cmd(rect: RectF, radii: [4]f32) Cmd {
    return .{
        .shape = .rect,
        .geo = .{ rect.x, rect.y, rect.width, rect.height },
        .radii = encode_radii(radii),
    };
}

pub fn pill_cmd(rect: RectF) Cmd {
    return .{
        .shape = .rect,
        .geo = .{ rect.x, rect.y, rect.width, rect.height },
        .radii = .{ PILL_RADIUS, PILL_RADIUS, PILL_RADIUS, PILL_RADIUS },
    };
}

pub fn circle_cmd(center: [2]f32, radius: f32) Cmd {
    return .{
        .shape = .circle,
        .geo = .{ center[0], center[1], @max(radius, 0), 0 },
    };
}

pub fn ring_cmd(center: [2]f32, radius: f32, thickness: f32) Cmd {
    return .{
        .shape = .ring,
        .geo = .{ center[0], center[1], @max(radius, 0), @max(thickness, 0) },
    };
}

pub fn arc_cmd(center: [2]f32, radius: f32, thickness: f32, start: f32, sweep: f32) Cmd {
    return .{
        .shape = .arc,
        .geo = .{ center[0], center[1], @max(radius, 0), @max(thickness, 0) },
        .ext = .{ start, sweep, 0, 0 },
    };
}

pub fn capsule_cmd(a: [2]f32, b: [2]f32, radius: f32) Cmd {
    return .{
        .shape = .capsule,
        .geo = .{ a[0], a[1], b[0], b[1] },
        .param = @max(radius, 0),
    };
}

pub fn triangle_cmd(p0: [2]f32, p1: [2]f32, p2: [2]f32) Cmd {
    return .{
        .shape = .triangle,
        .geo = .{ p0[0], p0[1], p1[0], p1[1] },
        .ext = .{ p2[0], p2[1], 0, 0 },
    };
}

pub fn diamond_cmd(rect: RectF) Cmd {
    return .{
        .shape = .diamond,
        .geo = .{ rect.x, rect.y, rect.width, rect.height },
    };
}

pub fn image_cmd(
    rect: RectF,
    radii: [4]f32,
    uv0: [2]f32,
    uv1: [2]f32,
    tint: Rgba,
) Cmd {
    return .{
        .op = .image,
        .shape = .rect,
        .geo = .{ rect.x, rect.y, rect.width, rect.height },
        .ext = .{ uv0[0], uv0[1], uv1[0], uv1[1] },
        .c0 = pack_rgba(tint),
        .radii = encode_radii(radii),
    };
}

pub fn group_cmd(rect: RectF, first: u16, count: u16) Cmd {
    return .{
        .shape = .group,
        .geo = .{ rect.x, rect.y, rect.width, rect.height },
        .first = first,
        .count = count,
    };
}

/// Tracks the last uploaded frame commands for byte-equal upload skipping in both cached
/// batch mode and direct frame mode.
pub const UploadState = struct {
    sent: std.ArrayList(Cmd) = .empty,
    staging: std.ArrayList(Cmd) = .empty,
    direct_cycled: bool = false,
    uploads: u64 = 0,
    skipped: u64 = 0,

    pub const DirectAction = enum {
        skip,
        cycle_prefix,
        upload_slot,
    };

    pub const DirectStep = struct {
        slot: u32,
        action: DirectAction,
    };

    pub fn deinit(state: *UploadState, gpa: std.mem.Allocator) void {
        state.sent.deinit(gpa);
        state.staging.deinit(gpa);
        state.* = .{};
    }

    pub fn invalidate(state: *UploadState) void {
        state.sent.clearRetainingCapacity();
        state.staging.clearRetainingCapacity();
        state.direct_cycled = false;
    }

    pub fn needs_upload(state: *const UploadState, cmds: []const Cmd) bool {
        if (cmds.len == 0) return false;
        return !Cmd.eql_bytes(state.sent.items, cmds);
    }

    pub fn record_uploaded(
        state: *UploadState,
        gpa: std.mem.Allocator,
        cmds: []const Cmd,
    ) std.mem.Allocator.Error!void {
        state.sent.clearRetainingCapacity();
        try state.sent.appendSlice(gpa, cmds);
        state.uploads += 1;
    }

    pub fn record_skipped(state: *UploadState) void {
        state.skipped += 1;
    }

    pub fn begin_direct(state: *UploadState) void {
        state.staging.clearRetainingCapacity();
        state.direct_cycled = false;
    }

    pub fn stage_direct(
        state: *UploadState,
        gpa: std.mem.Allocator,
        cmd: Cmd,
    ) std.mem.Allocator.Error!DirectStep {
        const slot: u32 = @intCast(state.staging.items.len);
        try state.staging.append(gpa, cmd);
        if (!state.direct_cycled and slot < state.sent.items.len and
            Cmd.eql_bytes(state.sent.items[slot .. slot + 1], &.{cmd}))
        {
            state.skipped += 1;
            return .{ .slot = slot, .action = .skip };
        }
        if (!state.direct_cycled) {
            state.direct_cycled = true;
            state.uploads += 1;
            return .{ .slot = slot, .action = .cycle_prefix };
        }
        state.uploads += 1;
        return .{ .slot = slot, .action = .upload_slot };
    }

    pub fn finish_direct(state: *UploadState, gpa: std.mem.Allocator) void {
        if (state.direct_cycled) {
            state.sent.clearRetainingCapacity();
            state.sent.appendSlice(gpa, state.staging.items) catch {
                state.sent.clearRetainingCapacity();
            };
        } else if (state.staging.items.len < state.sent.items.len) {
            state.sent.items.len = state.staging.items.len;
        }
        state.direct_cycled = false;
    }
};

/// State machine for non-nesting group-opacity fade layers (`overlay_start` / `overlay_end`).
pub const FadeState = struct {
    depth: u32 = 0,
    active: bool = false,
    alpha: u8 = 255,
    region: PixelRect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    saved_clip: ?PixelRect = null,

    pub const BeginAction = enum {
        activate,
        nested,
        skip,
    };

    pub const Composite = struct {
        region: PixelRect,
        alpha: u8,
        restore_clip: ?PixelRect,
    };

    pub const EndAction = union(enum) {
        none,
        composite: Composite,
    };

    pub fn begin(
        state: *FadeState,
        region: PixelRect,
        alpha: u8,
        current_clip: ?PixelRect,
    ) BeginAction {
        state.depth += 1;
        if (state.depth > 1) return .nested;
        if (alpha == 255 or region.is_empty()) {
            state.active = false;
            return .skip;
        }
        state.active = true;
        state.alpha = alpha;
        state.region = region;
        state.saved_clip = current_clip;
        return .activate;
    }

    pub fn cancel_activation(state: *FadeState) void {
        state.active = false;
    }

    pub fn end(state: *FadeState) EndAction {
        if (state.depth == 0) return .none;
        state.depth -= 1;
        if (state.depth > 0 or !state.active) return .none;
        state.active = false;
        return .{ .composite = .{
            .region = state.region,
            .alpha = state.alpha,
            .restore_clip = state.saved_clip,
        } };
    }

    pub fn reset(state: *FadeState) EndAction {
        const had_active = state.active;
        const result: EndAction = if (had_active) .{ .composite = .{
            .region = state.region,
            .alpha = state.alpha,
            .restore_clip = state.saved_clip,
        } } else .none;
        state.* = .{};
        return result;
    }
};

pub const GpuShapes = struct {
    gpa: ?std.mem.Allocator = null,
    status: Status = .unavailable,
    device: ?*c.SDL_GPUDevice = null,
    shader: ?*c.SDL_GPUShader = null,
    state: ?*c.SDL_GPURenderState = null,
    buffer: ?*c.SDL_GPUBuffer = null,
    transfer: ?*c.SDL_GPUTransferBuffer = null,
    capacity: usize = 0,
    white: ?*c.SDL_Texture = null,
    fade_layer: ?*c.SDL_Texture = null,
    fade_width: i32 = 0,
    fade_height: i32 = 0,
    upload: UploadState = .{},

    /// Requests SDL3's `"gpu"` renderer with Metal shader support on macOS.
    /// Returns null on non-macOS targets or when the GPU driver is unavailable.
    pub fn create_renderer(window: *c.SDL_Window) ?*c.SDL_Renderer {
        if (builtin.os.tag != .macos) return null;
        const props = c.SDL_CreateProperties();
        if (props == 0) return null;
        defer c.SDL_DestroyProperties(props);
        if (!c.SDL_SetStringProperty(props, c.SDL_PROP_RENDERER_CREATE_NAME_STRING, "gpu"))
            return null;
        if (!c.SDL_SetBooleanProperty(
            props,
            c.SDL_PROP_RENDERER_CREATE_GPU_SHADERS_MSL_BOOLEAN,
            true,
        )) return null;
        if (!c.SDL_SetPointerProperty(props, c.SDL_PROP_RENDERER_CREATE_WINDOW_POINTER, window))
            return null;
        return c.SDL_CreateRendererWithProperties(props);
    }

    /// Initializes the GPU SDF pipeline for `renderer`, or returns `.unavailable` when
    /// running on a software/non-GPU renderer or without MSL shader support.
    pub fn init(gpa: std.mem.Allocator, renderer: *c.SDL_Renderer) GpuShapes {
        var g: GpuShapes = .{ .gpa = gpa };
        const device = c.SDL_GetGPURendererDevice(renderer) orelse return g;
        if ((c.SDL_GetGPUShaderFormats(device) & c.SDL_GPU_SHADERFORMAT_MSL) == 0) return g;
        g.device = device;

        const white = c.SDL_CreateTexture(
            renderer,
            c.SDL_PIXELFORMAT_RGBA32,
            c.SDL_TEXTUREACCESS_STATIC,
            1,
            1,
        ) orelse {
            log.info("gpu shapes white texture failed: {s}", .{std.mem.span(c.SDL_GetError())});
            g.device = null;
            return g;
        };
        const pixel = [_]u8{ 255, 255, 255, 255 };
        if (!c.SDL_UpdateTexture(white, null, &pixel, 4) or
            !c.SDL_SetTextureBlendMode(white, c.SDL_BLENDMODE_BLEND))
        {
            log.info("gpu shapes white init failed: {s}", .{std.mem.span(c.SDL_GetError())});
            c.SDL_DestroyTexture(white);
            g.device = null;
            return g;
        }
        g.white = white;

        const shader_info: c.SDL_GPUShaderCreateInfo = .{
            .code_size = SDF_MSL.len,
            .code = SDF_MSL.ptr,
            .entrypoint = "main0",
            .format = c.SDL_GPU_SHADERFORMAT_MSL,
            .stage = c.SDL_GPU_SHADERSTAGE_FRAGMENT,
            .num_samplers = 1,
            .num_storage_buffers = 1,
        };
        g.shader = c.SDL_CreateGPUShader(device, &shader_info) orelse {
            log.info("gpu shapes shader failed: {s}", .{std.mem.span(c.SDL_GetError())});
            g.deinit();
            return .{ .gpa = gpa };
        };

        if (!g.reserve(renderer, INITIAL_CAPACITY)) {
            log.info("gpu shapes buffer failed: {s}", .{std.mem.span(c.SDL_GetError())});
            g.deinit();
            return .{ .gpa = gpa };
        }
        g.status = .ready;
        return g;
    }

    pub fn is_ready(g: *const GpuShapes) bool {
        return g.status == .ready and g.state != null and g.white != null;
    }

    pub fn deinit(g: *GpuShapes) void {
        if (g.state) |state| c.SDL_DestroyGPURenderState(state);
        if (g.device) |device| {
            if (g.buffer) |buffer| c.SDL_ReleaseGPUBuffer(device, buffer);
            if (g.transfer) |transfer| c.SDL_ReleaseGPUTransferBuffer(device, transfer);
            if (g.shader) |shader| c.SDL_ReleaseGPUShader(device, shader);
        }
        if (g.white) |white| c.SDL_DestroyTexture(white);
        if (g.fade_layer) |layer| c.SDL_DestroyTexture(layer);
        if (g.gpa) |gpa| g.upload.deinit(gpa);
        g.* = .{};
    }

    pub fn invalidate_fade_layer(g: *GpuShapes) void {
        if (g.fade_layer) |layer| c.SDL_DestroyTexture(layer);
        g.fade_layer = null;
        g.fade_width = 0;
        g.fade_height = 0;
    }

    /// Lazily creates or resizes the premultiplied render-target texture used for group
    /// opacity fades (`overlay_start` / `overlay_end`).
    pub fn ensure_fade_layer(
        g: *GpuShapes,
        renderer: *c.SDL_Renderer,
        width: i32,
        height: i32,
    ) ?*c.SDL_Texture {
        if (width <= 0 or height <= 0) return null;
        if (g.fade_layer != null and g.fade_width == width and g.fade_height == height) {
            return g.fade_layer;
        }
        g.invalidate_fade_layer();
        const texture = c.SDL_CreateTexture(
            renderer,
            c.SDL_PIXELFORMAT_RGBA32,
            c.SDL_TEXTUREACCESS_TARGET,
            width,
            height,
        ) orelse return null;
        if (!c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_BLEND_PREMULTIPLIED) or
            !c.SDL_SetTextureScaleMode(texture, c.SDL_SCALEMODE_NEAREST))
        {
            c.SDL_DestroyTexture(texture);
            return null;
        }
        g.fade_layer = texture;
        g.fade_width = width;
        g.fade_height = height;
        return texture;
    }

    fn reserve(g: *GpuShapes, renderer: *c.SDL_Renderer, needed: usize) bool {
        if (g.state != null and needed <= g.capacity) return true;
        const device = g.device orelse return false;
        const shader = g.shader orelse return false;
        _ = c.SDL_FlushRenderer(renderer);
        if (g.state) |state| c.SDL_DestroyGPURenderState(state);
        if (g.buffer) |buffer| c.SDL_ReleaseGPUBuffer(device, buffer);
        if (g.transfer) |transfer| c.SDL_ReleaseGPUTransferBuffer(device, transfer);
        g.state = null;
        g.buffer = null;
        g.transfer = null;
        g.upload.invalidate();

        const cap = @max(needed, @max(g.capacity * 2, INITIAL_CAPACITY));
        const byte_size = std.math.cast(u32, cap * @sizeOf(Cmd)) orelse return false;
        const buf_info: c.SDL_GPUBufferCreateInfo = .{
            .usage = c.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ,
            .size = byte_size,
        };
        const xfer_info: c.SDL_GPUTransferBufferCreateInfo = .{
            .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD,
            .size = byte_size,
        };
        g.buffer = c.SDL_CreateGPUBuffer(device, &buf_info);
        g.transfer = c.SDL_CreateGPUTransferBuffer(device, &xfer_info);
        if (g.buffer == null or g.transfer == null) {
            if (g.buffer) |b| c.SDL_ReleaseGPUBuffer(device, b);
            if (g.transfer) |t| c.SDL_ReleaseGPUTransferBuffer(device, t);
            g.buffer = null;
            g.transfer = null;
            g.capacity = 0;
            g.status = .unavailable;
            return false;
        }
        const buffers = [_]?*c.SDL_GPUBuffer{g.buffer};
        const state_info: c.SDL_GPURenderStateCreateInfo = .{
            .fragment_shader = shader,
            .num_storage_buffers = 1,
            .storage_buffers = &buffers,
        };
        g.state = c.SDL_CreateGPURenderState(renderer, &state_info);
        if (g.state == null) {
            g.status = .unavailable;
            return false;
        }
        g.capacity = cap;
        return true;
    }

    fn copy_slice(
        g: *GpuShapes,
        cmds: []const Cmd,
        offset_slots: usize,
        cycle: bool,
    ) bool {
        const device = g.device orelse return false;
        const transfer = g.transfer orelse return false;
        const buffer = g.buffer orelse return false;
        const bytes = std.mem.sliceAsBytes(cmds);
        const size = std.math.cast(u32, bytes.len) orelse return false;
        const offset = std.math.cast(u32, offset_slots * @sizeOf(Cmd)) orelse return false;
        const mapped = c.SDL_MapGPUTransferBuffer(device, transfer, true) orelse return false;
        const dst: [*]u8 = @ptrCast(mapped);
        @memcpy(dst[0..bytes.len], bytes);
        c.SDL_UnmapGPUTransferBuffer(device, transfer);

        const cb = c.SDL_AcquireGPUCommandBuffer(device) orelse return false;
        const copy_pass = c.SDL_BeginGPUCopyPass(cb) orelse {
            _ = c.SDL_SubmitGPUCommandBuffer(cb);
            return false;
        };
        const src_loc: c.SDL_GPUTransferBufferLocation = .{
            .transfer_buffer = transfer,
            .offset = 0,
        };
        const dst_reg: c.SDL_GPUBufferRegion = .{
            .buffer = buffer,
            .offset = offset,
            .size = size,
        };
        c.SDL_UploadToGPUBuffer(copy_pass, &src_loc, &dst_reg, cycle);
        c.SDL_EndGPUCopyPass(copy_pass);
        return c.SDL_SubmitGPUCommandBuffer(cb);
    }

    /// Uploads a frame's shape commands once, skipping the GPU transfer when byte-equal to
    /// the previously uploaded frame.
    pub fn upload_frame(g: *GpuShapes, renderer: *c.SDL_Renderer, cmds: []const Cmd) bool {
        if (!g.is_ready()) return false;
        if (cmds.len == 0) return true;
        if (!g.reserve(renderer, cmds.len)) return false;
        if (!g.upload.needs_upload(cmds)) {
            g.upload.record_skipped();
            return true;
        }
        _ = c.SDL_FlushRenderer(renderer);
        if (!g.copy_slice(cmds, 0, true)) return false;
        if (g.gpa) |gpa| {
            g.upload.record_uploaded(gpa, cmds) catch {
                g.upload.invalidate();
            };
        }
        return true;
    }

    pub fn begin_direct(g: *GpuShapes) void {
        g.upload.begin_direct();
    }

    pub fn finish_direct(g: *GpuShapes) void {
        if (g.gpa) |gpa| g.upload.finish_direct(gpa);
    }

    /// Stages, uploads (skipping unchanged slots), and draws a single command in direct
    /// non-cached paint mode.
    pub fn draw_direct(
        g: *GpuShapes,
        renderer: *c.SDL_Renderer,
        cmd: Cmd,
        quad: PixelRect,
        texture: ?*c.SDL_Texture,
        opacity: f32,
    ) bool {
        if (!g.is_ready()) return false;
        const gpa = g.gpa orelse return false;
        const needed = g.upload.staging.items.len + 1;
        const grew = needed > g.capacity;
        if (grew) {
            if (!g.reserve(renderer, needed)) return false;
        }
        const step = g.upload.stage_direct(gpa, cmd) catch return false;
        switch (step.action) {
            .skip => {},
            .cycle_prefix => {
                _ = c.SDL_FlushRenderer(renderer);
                if (!g.copy_slice(g.upload.staging.items, 0, true)) return false;
            },
            .upload_slot => {
                if (grew) {
                    if (!g.copy_slice(g.upload.staging.items, 0, true)) return false;
                } else {
                    if (!g.copy_slice(&.{cmd}, step.slot, false)) return false;
                }
            },
        }
        return g.draw_slot(renderer, step.slot, quad, texture, opacity);
    }

    /// Draws the command at `slot` over `quad` using the active GPU SDF fragment shader.
    pub fn draw_slot(
        g: *const GpuShapes,
        renderer: *c.SDL_Renderer,
        slot: u32,
        quad: PixelRect,
        texture: ?*c.SDL_Texture,
        opacity: f32,
    ) bool {
        if (!g.is_ready() or quad.is_empty()) return false;
        const tex = texture orelse g.white.?;
        const u: f32 = @floatFromInt(slot);
        const x0: f32 = @floatFromInt(quad.x);
        const y0: f32 = @floatFromInt(quad.y);
        const x1: f32 = @floatFromInt(quad.x + quad.width);
        const y1: f32 = @floatFromInt(quad.y + quad.height);
        const tint: c.SDL_FColor = .{ .r = 1, .g = 1, .b = 1, .a = opacity };
        const vertices = [_]c.SDL_Vertex{
            .{ .position = .{ .x = x0, .y = y0 }, .color = tint, .tex_coord = .{ .x = u, .y = 0 } },
            .{ .position = .{ .x = x1, .y = y0 }, .color = tint, .tex_coord = .{ .x = u, .y = 0 } },
            .{ .position = .{ .x = x1, .y = y1 }, .color = tint, .tex_coord = .{ .x = u, .y = 0 } },
            .{ .position = .{ .x = x0, .y = y1 }, .color = tint, .tex_coord = .{ .x = u, .y = 0 } },
        };
        const indices = [_]c_int{ 0, 1, 2, 0, 2, 3 };
        if (!c.SDL_SetGPURenderState(renderer, g.state)) return false;
        const ok = c.SDL_RenderGeometry(renderer, tex, &vertices, 4, &indices, 6);
        _ = c.SDL_SetGPURenderState(renderer, null);
        return ok;
    }
};

test "gpu shapes: Cmd layout matches Metal struct alignment and bit flags" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 80), @sizeOf(Cmd));
    try testing.expectEqual(@as(usize, 16), @alignOf(Cmd));
    try testing.expectEqual(@as(u8, 1), @as(u8, @bitCast(Flags{ .inset = true })));
    try testing.expectEqual(@as(u8, 2), @as(u8, @bitCast(Flags{ .stroke_place = .center })));
    try testing.expectEqual(@as(u8, 4), @as(u8, @bitCast(Flags{ .stroke_place = .outside })));
    try testing.expectEqual(@as(u8, 8), @as(u8, @bitCast(Flags{ .dashed = true })));
    try testing.expectEqual(@as(u8, 16), @as(u8, @bitCast(Flags{ .combine = .smooth })));
    try testing.expectEqual(@as(u8, 32), @as(u8, @bitCast(Flags{ .combine = .subtract })));
    try testing.expectEqual(@as(u8, 48), @as(u8, @bitCast(Flags{ .combine = .intersect })));

    const rgba: Rgba = .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x44 };
    try testing.expectEqual(@as(u32, 0x44332211), pack_rgba(rgba));
    try testing.expectEqual(@as(u8, 0), encode_radius(-3));
    try testing.expectEqual(@as(u8, 12), encode_radius(11.6));
    try testing.expectEqual(PILL_RADIUS, encode_radius(300));
    try testing.expect(SDF_MSL.len > 0);
}

test "gpu shapes: command builders encode rect, stroke, gradient, shadow, and SDF bounds" {
    const testing = std.testing;
    const fill_rgba: Rgba = .{ .r = 10, .g = 20, .b = 30, .a = 200 };
    const stroke_rgba: Rgba = .{ .r = 250, .g = 251, .b = 252, .a = 255 };

    const r = rect_cmd(.{ .x = 10, .y = 20, .width = 100, .height = 40 }, .{ 8, 8, 0, 0 })
        .with_fill(fill_rgba, 2, stroke_rgba, .inside, 6, 4);
    try testing.expectEqual(Op.shape, r.op);
    try testing.expectEqual(ShapeKind.rect, r.shape);
    try testing.expectEqual(FillKind.solid, r.fill);
    try testing.expectEqual([4]u8{ 8, 8, 0, 0 }, r.radii);
    try testing.expectEqual(@as(f32, 2), r.stroke);
    try testing.expect(r.flags.dashed);
    try testing.expectEqual(@as(f32, 6), r.param);
    try testing.expectEqual(@as(f32, 4), r.ext[0]);
    try testing.expectEqual(PixelRect{ .x = 9, .y = 19, .width = 102, .height = 42 }, r.bounds());

    const grad = rect_cmd(.{ .x = 0, .y = 0, .width = 50, .height = 20 }, .{ 4, 4, 4, 4 })
        .with_linear_gradient(fill_rgba, stroke_rgba, .{ 0, 0 }, .{ 50, 20 });
    try testing.expectEqual(FillKind.linear, grad.fill);
    try testing.expectEqual([4]f32{ 0, 0, 50, 20 }, grad.aux);

    const radial = circle_cmd(.{ 40, 50 }, 16)
        .with_radial_gradient(fill_rgba, stroke_rgba, .{ 40, 50 }, 16);
    try testing.expectEqual(FillKind.radial, radial.fill);
    try testing.expectEqual(ShapeKind.circle, radial.shape);
    try testing.expectEqual(
        PixelRect{ .x = 23, .y = 33, .width = 34, .height = 34 },
        radial.bounds(),
    );

    const sh = rect_cmd(.{ .x = 20, .y = 20, .width = 100, .height = 36 }, .{ 8, 8, 8, 8 })
        .with_shadow(.{ .a = 64 }, 4, .{ 0, 2 }, 0, false);
    try testing.expectEqual(Op.shadow, sh.op);
    try testing.expectEqual(@as(f32, 4), sh.blur);
    try testing.expectEqual(
        PixelRect{ .x = 7, .y = 9, .width = 126, .height = 62 },
        sh.bounds(),
    );

    const arc = arc_cmd(.{ 50, 50 }, 20, 4, 0, std.math.pi)
        .with_fill(fill_rgba, 0, .{}, .inside, 0, 0);
    try testing.expectEqual(ShapeKind.arc, arc.shape);
    try testing.expectEqual(
        PixelRect{ .x = 27, .y = 27, .width = 46, .height = 46 },
        arc.bounds(),
    );

    const cap = capsule_cmd(.{ 10, 15 }, .{ 40, 25 }, 3)
        .with_fill(fill_rgba, 0, .{}, .inside, 0, 0);
    try testing.expectEqual(
        PixelRect{ .x = 6, .y = 11, .width = 38, .height = 18 },
        cap.bounds(),
    );

    const tri = triangle_cmd(.{ 10, 20 }, .{ 50, 20 }, .{ 30, 50 })
        .with_fill(fill_rgba, 2, stroke_rgba, .center, 0, 0);
    try testing.expectEqual(
        PixelRect{ .x = 8, .y = 18, .width = 44, .height = 34 },
        tri.bounds(),
    );
}

test "gpu shapes: byte-equal upload skip in cached and direct modes" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var tracker: UploadState = .{};
    defer tracker.deinit(gpa);

    const a = rect_cmd(.{ .x = 1, .y = 2, .width = 30, .height = 10 }, .{ 4, 4, 4, 4 })
        .with_fill(.{ .r = 10, .g = 20, .b = 30, .a = 255 }, 0, .{}, .inside, 0, 0);
    const b = circle_cmd(.{ 25, 25 }, 8)
        .with_fill(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0, .{}, .inside, 0, 0);
    const frame1 = [_]Cmd{ a, b };

    try testing.expect(tracker.needs_upload(&frame1));
    try tracker.record_uploaded(gpa, &frame1);
    try testing.expectEqual(@as(u64, 1), tracker.uploads);

    // Byte-equal second frame skips the GPU upload.
    try testing.expect(!tracker.needs_upload(&frame1));
    tracker.record_skipped();
    try testing.expectEqual(@as(u64, 1), tracker.skipped);

    // Changing one byte forces an upload.
    var changed = b;
    changed.geo[2] = 9;
    const frame2 = [_]Cmd{ a, changed };
    try testing.expect(tracker.needs_upload(&frame2));
    try tracker.record_uploaded(gpa, &frame2);
    try testing.expectEqual(@as(u64, 2), tracker.uploads);

    // Direct mode skips unchanged slots and cycles on the first mutation.
    tracker.begin_direct();
    const s0 = try tracker.stage_direct(gpa, a);
    const s1 = try tracker.stage_direct(gpa, changed);
    tracker.finish_direct(gpa);
    try testing.expectEqual(UploadState.DirectAction.skip, s0.action);
    try testing.expectEqual(UploadState.DirectAction.skip, s1.action);

    tracker.begin_direct();
    const d0 = try tracker.stage_direct(gpa, a);
    const d1 = try tracker.stage_direct(gpa, b);
    const d2 = try tracker.stage_direct(gpa, a);
    tracker.finish_direct(gpa);
    try testing.expectEqual(UploadState.DirectAction.skip, d0.action);
    try testing.expectEqual(UploadState.DirectAction.cycle_prefix, d1.action);
    try testing.expectEqual(UploadState.DirectAction.upload_slot, d2.action);
}

test "gpu shapes: default unavailable state and fade layer state machine" {
    const testing = std.testing;
    const shapes: GpuShapes = .{};
    try testing.expectEqual(Status.unavailable, shapes.status);
    try testing.expect(!shapes.is_ready());

    var fade: FadeState = .{};
    const area: PixelRect = .{ .x = 10, .y = 12, .width = 80, .height = 40 };
    const clip: PixelRect = .{ .x = 0, .y = 0, .width = 200, .height = 100 };

    // Unbalanced end is ignored.
    try testing.expectEqual(FadeState.EndAction.none, fade.end());

    // Opaque fade skips the offscreen target while staying balanced.
    try testing.expectEqual(FadeState.BeginAction.skip, fade.begin(area, 255, clip));
    try testing.expectEqual(FadeState.EndAction.none, fade.end());

    // Translucent fade activates, ignores nested fades, and composites on outermost end.
    try testing.expectEqual(FadeState.BeginAction.activate, fade.begin(area, 128, clip));
    try testing.expect(fade.active);
    try testing.expectEqual(FadeState.BeginAction.nested, fade.begin(area, 64, null));
    try testing.expectEqual(FadeState.EndAction.none, fade.end());
    try testing.expect(fade.active);

    const finished = fade.end();
    switch (finished) {
        .none => return error.TestUnexpectedResult,
        .composite => |out| {
            try testing.expectEqual(area, out.region);
            try testing.expectEqual(@as(u8, 128), out.alpha);
            try testing.expectEqual(clip, out.restore_clip.?);
        },
    }
    try testing.expect(!fade.active);
    try testing.expectEqual(@as(u32, 0), fade.depth);

    // Unclosed fade unwinds cleanly via reset.
    try testing.expectEqual(FadeState.BeginAction.activate, fade.begin(area, 96, null));
    switch (fade.reset()) {
        .none => return error.TestUnexpectedResult,
        .composite => |out| try testing.expectEqual(@as(u8, 96), out.alpha),
    }
    try testing.expect(!fade.active);
    try testing.expectEqual(@as(u32, 0), fade.depth);
}
