//! Spinner: the loader circle that turns, a square of the control height in pixels and one
//! cell in cells. It takes no events and no tab stop. While shown it asks for its next
//! animation step; with reduce motion or disabled it stays still. `face` is the one turning
//! glyph: the loading state of Button and IconButton and a spinning Icon draw it too.

const std = @import("std");
const animation = @import("../animation.zig");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const metrics = @import("../metrics.zig");
const progress = @import("../progress.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Key = id_file.Key;
const ColorToken = command.ColorToken;
const SourceLocation = std.lang.SourceLocation;
const Window = elements.Window;

/// One turn.
pub const PERIOD_MS: u32 = 1000;

/// The loader circle in a quarter turns, clockwise: a terminal shows the turn with these.
pub const GLYPHS = [_][]const u8{ "◐", "◓", "◑", "◒" };

/// An icon at one spin angle: the cell glyph, and the turn of the pixel icon.
pub const Face = struct {
    glyph: []const u8,
    /// Clockwise, in radians.
    rotation: f32,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    size: metrics.ControlSize = .default,
    accessible_label: []const u8 = "Loading",
    color: ColorToken = .muted,
    /// A custom icon turns in pixels and stays still in cells.
    icon: command.Icon = .loader_circle,
    period_ms: u32 = PERIOD_MS,
    /// A still, faint icon.
    disabled: bool = false,
};

pub fn new(name: []const u8) Element {
    return elements.widget(.{ .lower = lower, .data = 0 })
        .id(name)
        .icon(.loader_circle)
        .text_color(.muted)
        .semantic(.progress);
}

fn lower(ctx: *Context, window: *Window, _: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    try draw(ctx, @src(), .{
        .tag = meta.tag,
        .size = meta.control_size,
        .accessible_label = if (meta.label.len > 0) meta.label else "Loading",
        .color = meta.text_color,
        .icon = meta.icon,
        .disabled = meta.disabled,
    });
}

/// `icon` at the spin angle now. The loader circle turns in quarters in cells; another icon
/// turns in pixels only. Still: the start face, and no next step.
pub fn face(
    ctx: *Context,
    src: SourceLocation,
    icon: command.Icon,
    period_ms: u32,
    still: bool,
) Face {
    assert(icon != .none);
    assert(period_ms > 0);
    const loader = icon == .loader_circle;
    const motion = !still and (ctx.metrics.unit == .pixel or loader);
    if (!motion) return .{ .glyph = if (loader) GLYPHS[0] else icon.glyph(), .rotation = 0 };
    const angle = animation.spin_angle(ctx, src, period_ms);
    assert(angle >= 0);
    const quarter: u32 = @intFromFloat(@floor(angle / (std.math.pi / 2.0)));
    const glyph = if (loader) GLYPHS[@min(quarter, GLYPHS.len - 1)] else icon.glyph();
    return .{ .glyph = glyph, .rotation = angle };
}

/// The spinner in begin/end code.
pub fn draw(ctx: *Context, src: SourceLocation, options: Options) Error!void {
    assert(options.accessible_label.len > 0);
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
    const now = face(ctx, src, options.icon, options.period_ms, options.disabled);
    _ = try element.label(ctx, src, now.glyph, .{
        .color = if (options.disabled) .faint else options.color,
        .icon = options.icon,
        .rotation = now.rotation,
        .icon_size = progress.icon_size_of(options.size),
        .wrap = .none,
    });
    ctx.close();
}
