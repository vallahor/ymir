//! The status of work in progress: a progress bar (a part done, or an indeterminate band that
//! moves) and a progress ring. Neither takes events or a tab stop. A shown indeterminate bar
//! asks for its next animation step (`anim_step`); with reduce motion it stays still. The
//! spinner is `kit/spinner.zig`.

const std = @import("std");
const metrics = @import("ymui").metrics;
const command = @import("ymui").command;
const id_file = @import("ymui").id;
const context = @import("ymui").context;
const element = @import("ymui").element;
const animation = @import("ymui").animation;
const badge_file = @import("badges.zig");
const Canvas = @import("ymui").Canvas;
const Arc = @import("plot.zig").Arc;

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const ColorToken = command.ColorToken;
const Tone = badge_file.Tone;
const SourceLocation = std.lang.SourceLocation;

/// The width of the indeterminate band, as a part of the track.
pub const band_part: f32 = 0.3;
/// The band goes from the start of the track to its end and back in this time.
pub const band_period_ms: u32 = 1600;

/// The icon face of a control size: small up to the default size.
pub fn icon_size_of(size: metrics.ControlSize) command.IconSize {
    return switch (size) {
        .compact, .default => .small,
        .medium => .medium,
        .large => .normal,
    };
}

/// The height of a track.
pub const Track = enum(u8) {
    /// Beside or under text: 4 logical pixels.
    thin,
    /// The main reading of its row, or a track with a tick: 6 logical pixels.
    medium,

    pub fn height(track: Track, frame: *const metrics.Metrics) f32 {
        return switch (track) {
            .thin => frame.gap(.sm),
            .medium => frame.px(6, 1),
        };
    }
};

pub const ProgressOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: element.Sizing = .grow,
    track: Track = .thin,
    tone: Tone = .accent,
    /// A mark at a part of the track from 0 to 1 (a limit, the time that passed).
    tick: ?f32 = null,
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
        .height = .{ .fixed = options.track.height(&ctx.metrics) },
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
    if (options.tick) |at| try tick_mark(ctx, clamp_part(at), options.track);
    ctx.close();
}

/// A mark that floats over the track, so it does not move the fill. A space before it takes
/// `at` of the track without the mark, so it stays inside the track at every width.
fn tick_mark(ctx: *Context, at: f32, track: Track) Error!void {
    // On a thin track a wide mark hides the end of the fill beside it.
    const mark: f32 = switch (track) {
        .thin => @floatFromInt(ctx.metrics.border(.hairline)),
        .medium => ctx.metrics.px(2, 1),
    };
    const height: element.Sizing = .{ .fixed = track.height(&ctx.metrics) };
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .percent = 1 },
        .height = height,
    });
    declaration.layout.padding.right = @intFromFloat(@ceil(mark));
    declaration.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .pointer_capture_mode = .passthrough,
        .z_index = ctx.layer.z(),
    };
    const id = try ctx.make_id(@src(), .none);
    try ctx.open(id, declaration, .{});
    defer ctx.close();
    _ = try element.box_begin(ctx, @src(), .{ .width = .{ .percent = at }, .height = height });
    element.box_end(ctx);
    _ = try element.box_begin(ctx, @src(), .{
        .width = .{ .fixed = mark },
        .height = height,
        .fill = .strong,
    });
    element.box_end(ctx);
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
