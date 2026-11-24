//! The status of work in progress: a spinner (the loader circle that turns) and a progress bar
//! (a part done, or an indeterminate band that moves). Neither takes events or a tab stop.
//! A shown spinner or indeterminate bar asks for its next animation step (`anim_step`); with
//! reduce motion both stay still and ask for nothing.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const animation = @import("animation.zig");
const badge_file = @import("badge.zig");
const Canvas = @import("canvas.zig");
const Arc = @import("plot.zig").Arc;

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const ColorToken = command.ColorToken;
const Tone = badge_file.Tone;
const SourceLocation = std.lang.SourceLocation;

/// One turn of the spinner.
pub const spin_period_ms: u32 = 1000;
/// The width of the indeterminate band, as a part of the track.
pub const band_part: f32 = 0.3;
/// The band goes from the start of the track to its end and back in this time.
pub const band_period_ms: u32 = 1600;

/// The loader circle in a quarter turns, clockwise: a terminal shows the turn with these.
pub const spin_glyphs = [_][]const u8{ "◐", "◓", "◑", "◒" };

/// The loader circle at one spin angle: the cell glyph, and the turn of the pixel icon.
pub const SpinFace = struct {
    glyph: []const u8,
    /// Clockwise, in radians.
    rotation: f32,

    pub const still: SpinFace = .{ .glyph = spin_glyphs[0], .rotation = 0 };
};

/// The loader circle at the spin angle now. While shown it asks for the next step; with
/// reduce motion it is still.
pub fn spin_face(ctx: *Context, src: SourceLocation) SpinFace {
    return spin_face_at(ctx, src, spin_period_ms);
}

fn spin_face_at(ctx: *Context, src: SourceLocation, period_ms: u32) SpinFace {
    const angle = animation.spin_angle(ctx, src, period_ms);
    std.debug.assert(angle >= 0);
    const quarter: u32 = @intFromFloat(@floor(angle / (std.math.pi / 2.0)));
    return .{ .glyph = spin_glyphs[@min(quarter, spin_glyphs.len - 1)], .rotation = angle };
}

/// The icon face of a control size: small up to the default size.
pub fn icon_size_of(size: metrics.ControlSize) command.IconSize {
    return switch (size) {
        .compact, .default => .small,
        .medium => .medium,
        .large => .normal,
    };
}

pub const SpinnerOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    size: metrics.ControlSize = .default,
    accessible_label: []const u8 = "Loading",
    color: ColorToken = .muted,
    /// A custom icon rotates in pixels and stays still in cells.
    icon: command.Icon = .loader_circle,
    period_ms: u32 = spin_period_ms,
    /// A still, faint icon.
    disabled: bool = false,
};

/// The loader circle that turns: a square of the control height in pixels, one cell in cells.
pub fn spinner(ctx: *Context, src: SourceLocation, options: SpinnerOptions) Error!void {
    std.debug.assert(options.accessible_label.len > 0);
    std.debug.assert(options.icon != .none);
    std.debug.assert(options.period_ms > 0);
    const id = try ctx.make_id(src, options.key);
    const side: element.Sizing = switch (ctx.metrics.unit) {
        .cell => .fit,
        .pixel => .{ .fixed = ctx.metrics.control_height(options.size) },
    };
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .progress,
        .accessible_label = options.accessible_label,
        .width = side,
        .height = side,
        .align_x = .center,
        .align_y = .center,
    });
    const show_motion = !options.disabled and (ctx.metrics.unit == .pixel or
        options.icon == .loader_circle);
    const face: SpinFace = if (show_motion) spin_face_at(ctx, src, options.period_ms) else .still;
    const glyph = if (options.icon == .loader_circle) face.glyph else options.icon.glyph();
    _ = try element.label(ctx, src, glyph, .{
        .color = if (options.disabled) .faint else options.color,
        .icon = options.icon,
        .rotation = face.rotation,
        .icon_size = icon_size_of(options.size),
        .wrap = .none,
    });
    ctx.close();
}

pub const ProgressOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: element.Sizing = .grow,
    tone: Tone = .accent,
    /// Empty: the percent done, or "Loading" while indeterminate.
    accessible_label: []const u8 = "",
    /// A faint fill.
    disabled: bool = false,
};

/// The bytes of "100%".
const percent_bytes_max = 4;

/// A track with the part done filled in the tone. `value` is the part done from 0 to 1 (a
/// value out of range is clamped); null: indeterminate, a band that moves along the track.
pub fn progress_bar(
    ctx: *Context,
    src: SourceLocation,
    value: ?f32,
    options: ProgressOptions,
) Error!void {
    const id = try ctx.make_id(src, options.key);
    const part: ?f32 = if (value) |done| clamp_part(done) else null;
    var percent_buffer: [percent_bytes_max]u8 = undefined;
    const accessible_label = if (options.accessible_label.len > 0)
        options.accessible_label
    else if (part) |done|
        percent_text(&percent_buffer, done)
    else
        "Loading";
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .progress,
        .accessible_label = accessible_label,
        .width = options.width,
        .height = .{ .fixed = ctx.metrics.gap(.sm) },
        .fill = .border,
        .radius = .pill,
    });
    const fill: ColorToken = if (options.disabled) .faint else badge_file.tone_color(options.tone);
    if (part) |done| {
        if (done > 0) try segment(ctx, src, .{ .text = "done" }, done, fill);
    } else {
        const offset = band_offset(ctx, src, options.disabled);
        if (offset > 0) try segment(ctx, src, .{ .text = "lead" }, offset, .none);
        try segment(ctx, src, .{ .text = "band" }, band_part, fill);
    }
    ctx.close();
}

pub const RingOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    size: metrics.ControlSize = .large,
    tone: Tone = .accent,
    /// Empty uses the percentage.
    accessible_label: []const u8 = "",
};

/// Open a progress ring and its centered content box. End with `progress_ring_end`.
/// In cells only the content is shown. In pixels the content is clipped inside the ring.
pub fn progress_ring_begin(
    ctx: *Context,
    src: SourceLocation,
    value: f32,
    options: RingOptions,
) Canvas.Error!void {
    const part = clamp_part(value);
    const pixel = ctx.metrics.unit == .pixel;
    const diameter = 2 * ctx.metrics.control_height(options.size);
    const side: element.Sizing = if (pixel) .{ .fixed = diameter } else .fit;
    const id = try ctx.make_id(src, options.key);
    var buffer: [percent_bytes_max]u8 = undefined;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .progress,
        .accessible_label = if (options.accessible_label.len > 0)
            options.accessible_label
        else
            percent_text(&buffer, part),
        .width = side,
        .height = side,
        .align_x = .center,
        .align_y = .center,
    });
    errdefer ctx.close();
    const stroke = @min(5, diameter * 0.15);
    if (pixel) try ring_face(ctx, diameter, stroke, part, badge_file.tone_color(options.tone));
    // A square with this side fits inside the inner circle, including its corners.
    const inner: element.Sizing = if (pixel)
        .{ .fixed = (diameter - 2 * stroke) / @sqrt(@as(f32, 2)) }
    else
        .fit;
    _ = try element.box_begin(ctx, @src(), .{
        .width = inner,
        .height = inner,
        .clip_x = pixel,
        .clip_y = pixel,
        .align_x = .center,
        .align_y = .center,
    });
}

pub fn progress_ring_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}

fn ring_face(
    ctx: *Context,
    diameter: f32,
    stroke: f32,
    part: f32,
    color: ColorToken,
) Canvas.Error!void {
    const layer = try ctx.make_id(@src(), .none);
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = diameter },
        .height = .{ .fixed = diameter },
    });
    declaration.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .pointer_capture_mode = .passthrough,
        .z_index = ctx.layer.z(),
    };
    try ctx.open(layer, declaration, .{});
    defer ctx.close();
    const canvas = try Canvas.canvas_begin(ctx, @src(), .{});
    defer Canvas.canvas_end(ctx);
    if (canvas.rect() == null) return;
    const radius = diameter / 2;
    var arc: Arc = .{
        .center = .{ .x = radius, .y = radius },
        .inner_radius = radius - stroke,
        .outer_radius = radius,
        .sweep = std.math.tau,
    };
    try arc.draw(canvas, .{ .fill = color, .alpha = 0.2 });
    if (part > 0) {
        arc.sweep = part * std.math.tau;
        try arc.draw(canvas, .{ .fill = color });
    }
}

/// A part of the track from 0 to 1; NaN is 0.
pub fn clamp_part(value: f32) f32 {
    if (std.math.isNan(value)) return 0;
    return std.math.clamp(value, 0, 1);
}

fn percent_text(buffer: *[percent_bytes_max]u8, part: f32) []const u8 {
    std.debug.assert(part >= 0 and part <= 1);
    const percent: u32 = @intFromFloat(@round(part * 100));
    return std.mem.print(buffer, "{d}%", .{percent}) catch unreachable;
}

/// The start of the band as a part of the track: a triangle wave from 0 to the end and back.
/// With reduce motion (or disabled) the band stays at the center.
fn band_offset(ctx: *Context, src: SourceLocation, disabled: bool) f32 {
    const travel = 1 - band_part;
    if (disabled) return travel / 2;
    const sample = animation.anim_step(ctx, src) orelse return travel / 2;
    const period: f32 = @floatFromInt(band_period_ms);
    const phase = @as(f32, @floatFromInt(sample % band_period_ms)) / period;
    const offset = travel * (1 - @abs(2 * phase - 1));
    std.debug.assert(offset >= 0 and offset <= travel);
    return offset;
}

fn segment(ctx: *Context, src: SourceLocation, key: Key, part: f32, fill: ColorToken) Error!void {
    std.debug.assert(part > 0 and part <= 1);
    _ = try element.box_begin(ctx, src, .{
        .key = key,
        .width = .{ .percent = part },
        .height = .grow,
        .fill = fill,
        .radius = if (fill == .none) .none else .pill,
    });
    element.box_end(ctx);
}
