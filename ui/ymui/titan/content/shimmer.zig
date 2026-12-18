//! A decorative shine over a label or a fixed-size box.

const std = @import("std");
const animation = @import("ymui").animation;
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const Key = @import("ymui").id.Key;
const metrics = @import("ymui").metrics;

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Motion = struct {
    enabled: bool = true,
    period_ms: u32 = 1_500,
    /// Width of the band in multiples of the frame's line height.
    band_lines: f32 = 3.5,
    direction: Direction = .right,
};

pub const Direction = enum(u8) { right, left };

pub const TextOptions = struct {
    label: element.LabelOptions = .{ .color = .muted, .wrap = .none },
    motion: Motion = .{},
};

pub const BoxOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    size: metrics.Size,
    radius: metrics.Radius = .chip,
    fill: command.ColorToken = .raised,
    highlight: command.ColorToken = .hover,
    motion: Motion = .{},
};

pub fn shimmer_text(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    options: TextOptions,
) Error!void {
    var label = options.label;
    label.shine = if (text.len > 0) sweep(ctx, src, options.motion) else null;
    _ = try element.label(ctx, src, text, label);
}

/// A static fill with a moving band. Reduced motion leaves just the fill.
pub fn shimmer_box(ctx: *Context, src: SourceLocation, options: BoxOptions) Error!void {
    const size = options.size;
    std.debug.assert(std.math.isFinite(size.width) and size.width > 0);
    std.debug.assert(std.math.isFinite(size.height) and size.height > 0);
    const id = try ctx.make_id(src, options.key);
    const half = @min(size.width, size.height) / 2;
    const token_radius = @min(ctx.metrics.radius(options.radius), half);
    const radius = if (options.radius == .pill) half else token_radius;
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
        .fill = options.fill,
        .align_y = .center,
    });
    const corners = if (ctx.metrics.unit == .pixel) radius else ctx.metrics.radius(options.radius);
    declaration.corner_radius = .{
        .top_left = corners,
        .top_right = corners,
        .bottom_left = corners,
        .bottom_right = corners,
    };
    try ctx.open(id, declaration, .{
        .tag = try ctx.add_tag(id, options.tag),
        .color = options.fill,
        .radius = options.radius,
    });
    defer ctx.close();
    const band = sweep(ctx, src, options.motion) orelse return;
    // Keep the rectangular band inside the rounded face at both ends of the sweep.
    const inset = if (ctx.metrics.unit == .pixel) radius / 2 else 0;
    const start = @max(inset, band.left(size.width));
    const end = @min(size.width - inset, band.left(size.width) + band.width);
    if (end <= start) return;
    _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = start } });
    ctx.close();
    _ = try element.box_begin(ctx, @src(), .{
        .width = .{ .fixed = end - start },
        .height = .{ .fixed = size.height - inset },
        .radius = if (ctx.metrics.unit == .pixel) .chip else .none,
        .fill = options.highlight,
    });
    ctx.close();
}

fn sweep(ctx: *Context, src: SourceLocation, motion: Motion) ?command.Sweep {
    std.debug.assert(motion.period_ms > 0);
    std.debug.assert(std.math.isFinite(motion.band_lines) and motion.band_lines > 0);
    if (!motion.enabled) return null;
    const sample = animation.anim_step(ctx, src) orelse return null;
    const elapsed: f32 = @floatFromInt(sample % motion.period_ms);
    const period: f32 = @floatFromInt(motion.period_ms);
    const phase = elapsed / period;
    return .{
        .phase = if (motion.direction == .right) phase else 1 - phase,
        .width = ctx.metrics.line * motion.band_lines,
    };
}
