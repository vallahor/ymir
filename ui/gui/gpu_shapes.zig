//! GPU signed-distance shape pipeline and premultiplied fade-layer resources on SDL3.
//!
//! When the SDL renderer uses the `"gpu"` driver with a shader format that this build has code
//! for (MSL on macOS, DXIL on Windows, SPIR-V on Vulkan; see `gpu_shaders.zig`), shapes upload
//! to a storage buffer (skipping byte-equal frames) and draw as quads with one SDF fragment
//! shader (`sdf.metal`, `sdf.frag.glsl`, `sdf.frag.hlsl`). A `BatchStream` coalesces instances
//! with one clip, texture and pipeline into one geometry call without a change of the visible
//! order. On software renderers or without shader code, initialization reports `.unavailable`
//! so callers fall back to the 2D paint path without error.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("sdl");
const ymui = @import("ymui");
const paint = @import("paint.zig");
const gpu_shaders = @import("gpu_shaders.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.gpu_shapes);
const Rgba = ymui.command.Rgba;
const PixelRect = paint.PixelRect;

pub const SDF_MSL = gpu_shaders.MSL_SOURCE;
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
    /// An atlas glyph: a coverage mask in the tint or an RGBA color glyph.
    glyph = 3,
    /// A member of a group: read through the group's `first`/`count`, never drawn alone.
    child = 4,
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
            .glyph => base,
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

/// How a glyph samples the atlas: coverage in the tint, or its own RGBA (color emoji).
pub const GlyphMode = enum(u8) {
    mask,
    color,
};

/// One atlas glyph over `rect`: `uv0`/`uv1` are the normalized atlas corners; `param` holds
/// the mode (0 mask, 1 color), as the shaders read it.
pub fn glyph_cmd(rect: RectF, uv0: [2]f32, uv1: [2]f32, tint: Rgba, mode: GlyphMode) Cmd {
    return .{
        .op = .glyph,
        .shape = .rect,
        .geo = .{ rect.x, rect.y, rect.width, rect.height },
        .ext = .{ uv0[0], uv0[1], uv1[0], uv1[1] },
        .c0 = pack_rgba(tint),
        .param = switch (mode) {
            .mask => 0,
            .color => 1,
        },
    };
}

/// The instances that one batch stream and one geometry call hold.
pub const BATCH_INSTANCES_MAX = 64;

/// What an instance draws.
pub const InstanceKind = enum(u8) {
    shape,
    shadow,
    image,
    glyph,

    /// A child draws only through its group, so it counts as the group's shape.
    pub fn from_op(op: Op) InstanceKind {
        return switch (op) {
            .shape, .child => .shape,
            .shadow => .shadow,
            .image => .image,
            .glyph => .glyph,
        };
    }

    pub fn batch_kind(kind: InstanceKind) BatchKind {
        return switch (kind) {
            .shape, .shadow => .solid,
            .image, .glyph => .sampled,
        };
    }
};

/// The pipelines of one draw call: solid instances sample the white texture, sampled ones
/// read their texture.
pub const BatchKind = enum(u8) {
    solid,
    sampled,
};

/// The texture of an instance: `white` for shapes and shadows, else an image or atlas page.
pub const TextureKey = enum(u32) {
    white = 0,
    _,
};

/// Where an instance draws and what it samples: the sort key of the batch stream.
pub const Placement = struct {
    clip: ?PixelRect = null,
    texture: TextureKey = .white,
    bounds: PixelRect,
};

pub const Instance = struct {
    /// The submission position: the visible order when instances overlap.
    z_order: u32,
    clip: ?PixelRect,
    texture: TextureKey,
    kind: InstanceKind,
    bounds: PixelRect,
    /// The index of the command in `BatchStream.cmds`.
    cmd_index: u32,
};

/// Instances with one key that draw in one call; `first`/`count` select `BatchStream.order`.
pub const Batch = struct {
    clip: ?PixelRect,
    texture: TextureKey,
    kind: BatchKind,
    /// The union of the member bounds: a conservative overlap test for later instances.
    bounds: PixelRect,
    first: u32,
    count: u32,

    fn accepts(batch: *const Batch, instance: *const Instance) bool {
        return batch.texture == instance.texture and
            batch.kind == instance.kind.batch_kind() and
            same_clip(batch.clip, instance.clip);
    }
};

pub const BatchStats = struct {
    instances_submitted: u64 = 0,
    batches_emitted: u64 = 0,
    draw_calls: u64 = 0,
    /// Instances that share a draw call with an earlier instance.
    coalesced_count: u64 = 0,
};

/// A fixed-capacity stream of draw instances in submission order. `build_batches` groups the
/// instances with one key into contiguous batches; an instance moves ahead of a later batch
/// only when it overlaps none of that batch's instances, so the visible order stays the same.
/// No allocation: the storage is inline.
pub const BatchStream = struct {
    cmds: [BATCH_INSTANCES_MAX]Cmd = undefined,
    instances: [BATCH_INSTANCES_MAX]Instance = undefined,
    /// Instance indices in draw order, valid after `build_batches`.
    order: [BATCH_INSTANCES_MAX]u32 = undefined,
    batch_of: [BATCH_INSTANCES_MAX]u32 = undefined,
    batches: [BATCH_INSTANCES_MAX]Batch = undefined,
    len: u32 = 0,
    batch_count: u32 = 0,
    stats: BatchStats = .{},

    pub fn is_full(stream: *const BatchStream) bool {
        return stream.len == BATCH_INSTANCES_MAX;
    }

    /// Empties the stream; the stats stay.
    pub fn reset(stream: *BatchStream) void {
        stream.len = 0;
        stream.batch_count = 0;
    }

    pub fn push(
        stream: *BatchStream,
        cmd: Cmd,
        placement: Placement,
    ) error{StreamFull}!void {
        assert(cmd.op != .child);
        if (stream.is_full()) return error.StreamFull;
        const index = stream.len;
        stream.cmds[index] = cmd;
        stream.instances[index] = .{
            .z_order = index,
            .clip = placement.clip,
            .texture = placement.texture,
            .kind = .from_op(cmd.op),
            .bounds = placement.bounds,
            .cmd_index = index,
        };
        stream.len = index + 1;
    }

    /// Groups the instances into batches and fills `order`; each batch is one draw call.
    pub fn build_batches(stream: *BatchStream) []const Batch {
        stream.batch_count = 0;
        for (stream.instances[0..stream.len], 0..) |*instance, index| {
            if (stream.find_batch(instance)) |target| {
                const batch = &stream.batches[target];
                batch.count += 1;
                batch.bounds = rect_union(batch.bounds, instance.bounds);
                stream.batch_of[index] = target;
            } else {
                assert(stream.batch_count < BATCH_INSTANCES_MAX);
                stream.batches[stream.batch_count] = .{
                    .clip = instance.clip,
                    .texture = instance.texture,
                    .kind = instance.kind.batch_kind(),
                    .bounds = instance.bounds,
                    .first = 0,
                    .count = 1,
                };
                stream.batch_of[index] = stream.batch_count;
                stream.batch_count += 1;
            }
        }
        const batches = stream.batches[0..stream.batch_count];
        var first: u32 = 0;
        for (batches) |*batch| {
            batch.first = first;
            first += batch.count;
            batch.count = 0;
        }
        assert(first == stream.len);
        for (stream.batch_of[0..stream.len], 0..) |target, index| {
            const batch = &batches[target];
            stream.order[batch.first + batch.count] = @intCast(index);
            batch.count += 1;
        }
        stream.stats.instances_submitted += stream.len;
        stream.stats.batches_emitted += stream.batch_count;
        stream.stats.draw_calls += stream.batch_count;
        stream.stats.coalesced_count += stream.len - stream.batch_count;
        return batches;
    }

    /// The latest batch with the instance's key that no later batch blocks by overlap.
    fn find_batch(stream: *const BatchStream, instance: *const Instance) ?u32 {
        var index = stream.batch_count;
        while (index > 0) {
            index -= 1;
            const batch = &stream.batches[index];
            if (batch.accepts(instance)) return index;
            if (overlaps(batch.bounds, instance.bounds)) return null;
        }
        return null;
    }

    /// Copies the commands and quads of `batch` in draw order; returns their count.
    pub fn gather(
        stream: *const BatchStream,
        batch: Batch,
        cmds: *[BATCH_INSTANCES_MAX]Cmd,
        quads: *[BATCH_INSTANCES_MAX]PixelRect,
    ) u32 {
        for (stream.order[batch.first..][0..batch.count], 0..) |index, slot| {
            cmds[slot] = stream.cmds[stream.instances[index].cmd_index];
            quads[slot] = stream.instances[index].bounds;
        }
        return batch.count;
    }
};

fn overlaps(a: PixelRect, b: PixelRect) bool {
    return !a.intersect(b).is_empty();
}

fn rect_union(a: PixelRect, b: PixelRect) PixelRect {
    if (a.is_empty()) return b;
    if (b.is_empty()) return a;
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.width, b.x + b.width);
    const y1 = @max(a.y + a.height, b.y + b.height);
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

fn same_clip(a: ?PixelRect, b: ?PixelRect) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return left.x == right.x and left.y == right.y and
        left.width == right.width and left.height == right.height;
}

/// Tracks the last uploaded frame commands for byte-equal upload skipping in both cached
/// batch mode and direct frame mode.
pub const UploadState = struct {
    sent: std.ArrayList(Cmd) = .empty,
    staging: std.ArrayList(Cmd) = .empty,
    direct_cycled: bool = false,
    /// The first staged slot that the GPU buffer does not have yet.
    pending: ?u32 = null,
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
        state.pending = null;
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
        state.pending = null;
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
        if (state.pending == null) state.pending = slot;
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
    /// The shader format of the loaded pipeline.
    format: ?gpu_shaders.ShaderFormat = null,
    batch_stats: BatchStats = .{},

    /// Requests SDL3's `"gpu"` renderer with the shader format of this OS: MSL on macOS,
    /// DXIL (or SPIR-V) on Windows and SPIR-V on Linux, when this build has code for it.
    /// Returns null (use the 2D renderer) without shader code or a GPU driver.
    pub fn create_renderer(window: *c.SDL_Window) ?*c.SDL_Renderer {
        const os = builtin.os.tag;
        const format: gpu_shaders.ShaderFormat = switch (os) {
            .macos => .msl,
            .windows, .linux => gpu_shaders.requested_format(
                os,
                gpu_shaders.available_formats(),
            ) orelse return null,
            else => return null,
        };
        const props = c.SDL_CreateProperties();
        if (props == 0) return null;
        defer c.SDL_DestroyProperties(props);
        if (!c.SDL_SetStringProperty(props, c.SDL_PROP_RENDERER_CREATE_NAME_STRING, "gpu"))
            return null;
        if (!c.SDL_SetBooleanProperty(props, format.renderer_property(), true)) return null;
        if (!c.SDL_SetPointerProperty(props, c.SDL_PROP_RENDERER_CREATE_WINDOW_POINTER, window))
            return null;
        return c.SDL_CreateRendererWithProperties(props);
    }

    /// Initializes the GPU SDF pipeline for `renderer`, or returns `.unavailable` on a
    /// software/non-GPU renderer or when the device accepts no format with shader code.
    pub fn init(gpa: std.mem.Allocator, renderer: *c.SDL_Renderer) GpuShapes {
        var g: GpuShapes = .{ .gpa = gpa };
        const device = c.SDL_GetGPURendererDevice(renderer) orelse return g;
        const format = gpu_shaders.select_shader_format(
            builtin.os.tag,
            c.SDL_GetGPUShaderFormats(device),
            gpu_shaders.available_formats(),
        ) orelse return g;
        const code = gpu_shaders.bytecode(format) orelse return g;
        g.device = device;
        g.format = format;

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

        const shader_info = gpu_shaders.fragment_create_info(format, code);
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
        // The draws so far read the old buffer.
        g.send_pending();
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

    /// Uploads the slots that changed since the first one of the frame, in one submit. SDL
    /// submits the draws of a frame at the present, so the slots arrive before they are read.
    pub fn send_pending(g: *GpuShapes) void {
        const first = g.upload.pending orelse return;
        g.upload.pending = null;
        if (g.copy_slice(g.upload.staging.items[first..], first, false)) return;
        log.warn("gpu shapes upload failed: {s}", .{std.mem.span(c.SDL_GetError())});
        g.upload.invalidate();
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
        g.send_pending();
        if (g.gpa) |gpa| g.upload.finish_direct(gpa);
    }

    /// Stages and draws a single command in direct non-cached paint mode. A changed slot is
    /// uploaded with the others of the frame (`send_pending`).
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
        if (needed > g.capacity and !g.reserve(renderer, needed)) return false;
        const step = g.upload.stage_direct(gpa, cmd) catch return false;
        switch (step.action) {
            .skip, .upload_slot => {},
            .cycle_prefix => {
                _ = c.SDL_FlushRenderer(renderer);
                if (!g.copy_slice(g.upload.staging.items, 0, true)) return false;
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

    /// Stages `cmds` as `draw_direct` does (skipping unchanged slots), then draws
    /// them in one geometry call, one quad per command in order.
    pub fn draw_direct_batch(
        g: *GpuShapes,
        renderer: *c.SDL_Renderer,
        cmds: []const Cmd,
        quads: []const PixelRect,
        texture: ?*c.SDL_Texture,
        opacity: f32,
    ) bool {
        assert(cmds.len == quads.len);
        assert(cmds.len <= BATCH_INSTANCES_MAX);
        if (!g.is_ready()) return false;
        if (cmds.len == 0) return true;
        const gpa = g.gpa orelse return false;
        const needed = g.upload.staging.items.len + cmds.len;
        if (needed > g.capacity and !g.reserve(renderer, needed)) return false;
        const first: u32 = @intCast(g.upload.staging.items.len);
        for (cmds) |cmd| {
            const step = g.upload.stage_direct(gpa, cmd) catch return false;
            switch (step.action) {
                .skip, .upload_slot => {},
                .cycle_prefix => {
                    _ = c.SDL_FlushRenderer(renderer);
                    if (!g.copy_slice(g.upload.staging.items, 0, true)) return false;
                },
            }
        }
        if (!g.draw_slots(renderer, first, quads, texture, opacity)) return false;
        g.batch_stats.instances_submitted += cmds.len;
        g.batch_stats.batches_emitted += 1;
        g.batch_stats.draw_calls += 1;
        g.batch_stats.coalesced_count += cmds.len - 1;
        return true;
    }

    /// Draws the commands at slots `first_slot..` over `quads` in one geometry call.
    fn draw_slots(
        g: *const GpuShapes,
        renderer: *c.SDL_Renderer,
        first_slot: u32,
        quads: []const PixelRect,
        texture: ?*c.SDL_Texture,
        opacity: f32,
    ) bool {
        assert(quads.len <= BATCH_INSTANCES_MAX);
        if (!g.is_ready()) return false;
        const tex = texture orelse g.white.?;
        const tint: c.SDL_FColor = .{ .r = 1, .g = 1, .b = 1, .a = opacity };
        var vertices: [BATCH_INSTANCES_MAX * 4]c.SDL_Vertex = undefined;
        var indices: [BATCH_INSTANCES_MAX * 6]c_int = undefined;
        var quad_count: u32 = 0;
        for (quads, 0..) |quad, index| {
            if (quad.is_empty()) continue;
            const slot: u32 = first_slot + @as(u32, @intCast(index));
            const u: f32 = @floatFromInt(slot);
            const x0: f32 = @floatFromInt(quad.x);
            const y0: f32 = @floatFromInt(quad.y);
            const x1: f32 = @floatFromInt(quad.x + quad.width);
            const y1: f32 = @floatFromInt(quad.y + quad.height);
            const corners = [4][2]f32{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } };
            const base = quad_count * 4;
            for (corners, 0..) |corner, k| {
                vertices[base + k] = .{
                    .position = .{ .x = corner[0], .y = corner[1] },
                    .color = tint,
                    .tex_coord = .{ .x = u, .y = 0 },
                };
            }
            const v: c_int = @intCast(base);
            indices[quad_count * 6 ..][0..6].* = .{ v, v + 1, v + 2, v, v + 2, v + 3 };
            quad_count += 1;
        }
        if (quad_count == 0) return true;
        if (!c.SDL_SetGPURenderState(renderer, g.state)) return false;
        const ok = c.SDL_RenderGeometry(
            renderer,
            tex,
            &vertices,
            @intCast(quad_count * 4),
            &indices,
            @intCast(quad_count * 6),
        );
        _ = c.SDL_SetGPURenderState(renderer, null);
        return ok;
    }
};

test "gpu shapes: Cmd layout matches Metal struct alignment and bit flags" {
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
    const d3 = try tracker.stage_direct(gpa, b);
    // The changed slots after the first one wait for one upload.
    try testing.expectEqual(d2.slot, tracker.pending.?);
    try testing.expectEqual(d2.slot + 1, d3.slot);
    tracker.finish_direct(gpa);
    try testing.expectEqual(UploadState.DirectAction.skip, d0.action);
    try testing.expectEqual(UploadState.DirectAction.cycle_prefix, d1.action);
    try testing.expectEqual(UploadState.DirectAction.upload_slot, d2.action);
}

test "gpu shapes: default unavailable state and fade layer state machine" {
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

const testing = std.testing;

test {
    _ = gpu_shaders;
}

test "gpu shapes: Cmd op byte and payload offsets for shape, shadow, image and glyph" {
    const rect: RectF = .{ .x = 4, .y = 6, .width = 20, .height = 10 };
    const red: Rgba = .{ .r = 255, .a = 255 };
    const shape = rect_cmd(rect, .{ 2, 2, 2, 2 }).with_fill(red, 0, red, .inside, 0, 0);
    const shadow = rect_cmd(rect, .{ 0, 0, 0, 0 }).with_shadow(red, 3, .{ 1, 2 }, 4, false);
    const image = image_cmd(rect, .{ 0, 0, 0, 0 }, .{ 0.25, 0.5 }, .{ 0.75, 1 }, red);
    const glyph = glyph_cmd(rect, .{ 0.125, 0.25 }, .{ 0.5, 0.75 }, red, .mask);
    const cases = [_]struct { cmd: Cmd, op: u8 }{
        .{ .cmd = shape, .op = 0 },
        .{ .cmd = shadow, .op = 1 },
        .{ .cmd = image, .op = 2 },
        .{ .cmd = glyph, .op = 3 },
    };
    for (cases) |case| {
        const bytes = std.mem.asBytes(&case.cmd);
        try testing.expectEqual(80, bytes.len);
        try testing.expectEqual(case.op, bytes[72]);
        try testing.expectEqual(@backingInt(ShapeKind.rect), bytes[73]);
        try testing.expectEqual(rect.x, std.mem.bytesToValue(f32, bytes[0..4]));
        try testing.expectEqual(rect.height, std.mem.bytesToValue(f32, bytes[12..16]));
        try testing.expectEqual(pack_rgba(red), std.mem.readInt(u32, bytes[48..52], .little));
    }
    const shadow_bytes = std.mem.asBytes(&shadow);
    try testing.expectEqual(@as(f32, 3), std.mem.bytesToValue(f32, shadow_bytes[60..64]));
    try testing.expectEqual(@as(f32, 4), std.mem.bytesToValue(f32, shadow_bytes[40..44]));
    const image_bytes = std.mem.asBytes(&image);
    try testing.expectEqual(@as(f32, 0.75), std.mem.bytesToValue(f32, image_bytes[24..28]));
    const glyph_bytes = std.mem.asBytes(&glyph);
    try testing.expectEqual(@as(f32, 0.125), std.mem.bytesToValue(f32, glyph_bytes[16..20]));
    try testing.expectEqual(@as(f32, 0), std.mem.bytesToValue(f32, glyph_bytes[64..68]));
    try testing.expectEqual(4, @backingInt(Op.child));
}

test "gpu shapes: glyph_cmd encodes the atlas area, tint, mode and exact bounds" {
    const rect: RectF = .{ .x = 10, .y = 20, .width = 8, .height = 12 };
    const tint: Rgba = .{ .r = 10, .g = 20, .b = 30, .a = 200 };
    const mask = glyph_cmd(rect, .{ 0.5, 0 }, .{ 0.75, 0.5 }, tint, .mask);
    try testing.expectEqual(Op.glyph, mask.op);
    try testing.expectEqual(@as(f32, 0), mask.param);
    try testing.expectEqual(pack_rgba(tint), mask.c0);
    try testing.expectEqual([4]f32{ 0.5, 0, 0.75, 0.5 }, mask.ext);
    const color = glyph_cmd(rect, .{ 0, 0 }, .{ 1, 1 }, tint, .color);
    try testing.expectEqual(@as(f32, 1), color.param);
    const bounds = mask.bounds();
    try testing.expectEqual(PixelRect{ .x = 10, .y = 20, .width = 8, .height = 12 }, bounds);
    try testing.expectEqual(InstanceKind.glyph, InstanceKind.from_op(mask.op));
    try testing.expectEqual(BatchKind.sampled, InstanceKind.glyph.batch_kind());
}

fn test_box(x: i32, y: i32, size: i32) PixelRect {
    return .{ .x = x, .y = y, .width = size, .height = size };
}

test "gpu shapes: batch stream coalesces disjoint instances with one key" {
    var stream: BatchStream = .{};
    const shape = rect_cmd(.{ .x = 0, .y = 0, .width = 4, .height = 4 }, .{ 0, 0, 0, 0 });
    const glyph = glyph_cmd(.{ .x = 0, .y = 0, .width = 4, .height = 4 }, .{ 0, 0 }, .{ 1, 1 }, .{
        .a = 255,
    }, .mask);
    const page: TextureKey = @fromBackingInt(@intCast(7));
    // shape, glyph, shape, glyph side by side: two batches.
    for (0..4) |index| {
        const x: i32 = @intCast(index * 10);
        if (index % 2 == 0) {
            try stream.push(shape, .{ .bounds = test_box(x, 0, 4) });
        } else {
            try stream.push(glyph, .{ .texture = page, .bounds = test_box(x, 0, 4) });
        }
    }
    const batches = stream.build_batches();
    try testing.expectEqual(2, batches.len);
    try testing.expectEqual(BatchKind.solid, batches[0].kind);
    try testing.expectEqual(page, batches[1].texture);
    try testing.expectEqualSlices(u32, &.{ 0, 2, 1, 3 }, stream.order[0..4]);
    try testing.expectEqual(4, stream.stats.instances_submitted);
    try testing.expectEqual(2, stream.stats.draw_calls);
    try testing.expectEqual(2, stream.stats.coalesced_count);
    try testing.expect(stream.stats.draw_calls <= batches.len);

    var cmds: [BATCH_INSTANCES_MAX]Cmd = undefined;
    var quads: [BATCH_INSTANCES_MAX]PixelRect = undefined;
    try testing.expectEqual(2, stream.gather(batches[1], &cmds, &quads));
    try testing.expectEqual(Op.glyph, cmds[0].op);
    try testing.expectEqual(test_box(30, 0, 4), quads[1]);

    // An overlap blocks the move: shape, glyph over it, shape over the glyph stay in order.
    stream.reset();
    try stream.push(shape, .{ .bounds = test_box(0, 0, 4) });
    try stream.push(glyph, .{ .texture = page, .bounds = test_box(2, 2, 4) });
    try stream.push(shape, .{ .bounds = test_box(3, 3, 4) });
    try testing.expectEqual(3, stream.build_batches().len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, stream.order[0..3]);

    // A different clip is a different batch.
    stream.reset();
    try stream.push(shape, .{ .bounds = test_box(0, 0, 4) });
    try stream.push(shape, .{ .clip = test_box(0, 0, 100), .bounds = test_box(10, 0, 4) });
    try testing.expectEqual(2, stream.build_batches().len);

    while (!stream.is_full()) try stream.push(shape, .{ .bounds = test_box(0, 0, 1) });
    try testing.expectError(error.StreamFull, stream.push(shape, .{ .bounds = test_box(0, 0, 1) }));
}

test "gpu shapes: batch stream never reorders overlapping instances" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const shape = rect_cmd(.{ .x = 0, .y = 0, .width = 4, .height = 4 }, .{ 0, 0, 0, 0 });
    const image = image_cmd(
        .{ .x = 0, .y = 0, .width = 4, .height = 4 },
        .{ 0, 0, 0, 0 },
        .{ 0, 0 },
        .{ 1, 1 },
        .{ .a = 255 },
    );
    var stream: BatchStream = .{};
    for (0..200) |_| {
        stream.reset();
        const count = random.intRangeAtMost(u32, 1, BATCH_INSTANCES_MAX);
        for (0..count) |_| {
            const texture: TextureKey = @fromBackingInt(@intCast(random.uintLessThan(u32, 3)));
            const cmd = if (texture == .white) shape else image;
            const box: PixelRect = .{
                .x = random.intRangeAtMost(i32, 0, 200),
                .y = random.intRangeAtMost(i32, 0, 200),
                .width = random.intRangeAtMost(i32, 0, 40),
                .height = random.intRangeAtMost(i32, 0, 40),
            };
            try stream.push(cmd, .{ .texture = texture, .bounds = box });
        }
        const batches = stream.build_batches();
        try testing.expect(batches.len <= count);
        var position: [BATCH_INSTANCES_MAX]u32 = undefined;
        for (stream.order[0..count], 0..) |index, at| position[index] = @intCast(at);
        for (0..count) |i| {
            for (i + 1..count) |j| {
                if (!overlaps(stream.instances[i].bounds, stream.instances[j].bounds)) continue;
                try testing.expect(position[i] < position[j]);
            }
        }
        for (batches) |batch| {
            for (stream.order[batch.first..][0..batch.count]) |index| {
                try testing.expect(batch.accepts(&stream.instances[index]));
            }
        }
    }
    try testing.expect(stream.stats.draw_calls <= stream.stats.instances_submitted);
}

test "gpu shapes: steady-state direct frames stage and batch without heap allocation" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const gpa = failing.allocator();
    var upload: UploadState = .{};
    defer upload.deinit(testing.allocator);
    var stream: BatchStream = .{};
    const shape = rect_cmd(.{ .x = 0, .y = 0, .width = 4, .height = 4 }, .{ 0, 0, 0, 0 });
    for (0..4) |frame| {
        // The first frame grows the staging buffers; later frames reuse their capacity.
        if (frame == 1) failing.fail_index = failing.alloc_index;
        upload.begin_direct();
        stream.reset();
        for (0..BATCH_INSTANCES_MAX) |index| {
            const x: i32 = @intCast(index * 8);
            try stream.push(shape, .{ .bounds = test_box(x, 0, 4) });
            _ = try upload.stage_direct(gpa, shape);
        }
        try testing.expectEqual(1, stream.build_batches().len);
        upload.finish_direct(gpa);
        try testing.expectEqual(BATCH_INSTANCES_MAX, upload.sent.items.len);
    }
}
