//! Buttons in variants and sizes: a text button with a leading and a trailing icon and a
//! loading state, and a square button with an icon only. Each reads its events before it
//! draws (`element.interact`); Enter or Space fires it while it holds the focus, and the focus
//! ring shows after Tab only. A disabled or loading button takes no event and no tab stop.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const style_file = @import("style.zig");
const progress = @import("progress.zig");
const tooltip = @import("tooltip.zig");

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const ControlSize = metrics.ControlSize;
const StyleId = style_file.StyleId;
const SourceLocation = std.lang.SourceLocation;

pub const Variant = enum(u8) {
    /// The main action: the accent fill.
    primary,
    /// A framed button: the default.
    secondary,
    /// No fill until hovered.
    subtle,
    /// A destructive action.
    danger,
    /// A quiet button with a muted glyph.
    icon,
    /// An action in the text: accent text, underlined while hovered.
    link,

    pub fn style(variant: Variant) StyleId {
        return switch (variant) {
            .primary => .tinted,
            .secondary => .filled,
            .subtle => .subtle,
            .danger => .danger,
            .icon => .icon,
            .link => .link,
        };
    }
};

pub const ButtonOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    variant: Variant = .secondary,
    size: ControlSize = .default,
    /// The icon before the text.
    icon: command.Icon = .none,
    /// The icon after the text.
    trailing_icon: command.Icon = .none,
    /// A spinner replaces the leading icon. Loading does not fire.
    loading: bool = false,
    /// The chosen look (a pressed toolbar button).
    on: bool = false,
    disabled: bool = false,
    /// As wide as its parent.
    full_width: bool = false,
    tab_index: u16 = 0,
    /// Optional hit from a caller that manages focus. Its ID must be registered in this scope
    /// by `ctx.make_id`; the button does not read events or use `key` in this case.
    interaction: ?element.Interaction = null,
};

/// A button with a text, in the height of its size. True on a click (a left press and its
/// release on it) and on Enter or Space while it holds the focus; never while loading.
pub fn button(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    options: ButtonOptions,
) Error!bool {
    std.debug.assert(text.len > 0);
    const inert = options.disabled or options.loading;
    const hit = try interaction_of(ctx, src, options.key, options.interaction, .{
        .disabled = inert,
        .tab_index = options.tab_index,
    });
    const id = hit.id;
    // A loading danger button keeps its normal tint. It is still disabled for input.
    const disabled_look = options.disabled or (options.loading and options.variant != .danger);
    const states = hit.states(options.on, disabled_look);
    const style_id = options.variant.style();
    const resolved = try element.resolve_hover(ctx, src, id, style_id, states);
    try element.styled_open(ctx, id, resolved, frame_options(ctx, .{
        .size = options.size,
        .tag = options.tag,
        .accessible_label = text,
        .width = if (options.full_width) .grow else .fit,
        .resting_border = ctx.options.theme.style_of(style_id).border,
        .square = false,
    }));
    const icon_size = progress.icon_size_of(options.size);
    if (options.loading) {
        const face = progress.spin_face(ctx, src);
        _ = try element.label(ctx, src, face.glyph, .{
            .key = .{ .text = "leading" },
            .color = resolved.text(),
            .opacity = resolved.look.text_opacity,
            .icon = .loader_circle,
            .rotation = face.rotation,
            .icon_size = icon_size,
            .wrap = .none,
        });
    } else if (options.icon != .none) {
        _ = try element.label(ctx, src, options.icon.glyph(), .{
            .key = .{ .text = "leading" },
            .color = resolved.text(),
            .opacity = resolved.look.text_opacity,
            .icon = options.icon,
            .icon_size = icon_size,
            .wrap = .none,
        });
    }
    var mods = resolved.focus_mark(&ctx.metrics);
    if (options.variant == .link and hit.hovered) mods.underline = true;
    _ = try element.label(ctx, src, text, .{
        .color = resolved.text(),
        .opacity = resolved.look.text_opacity,
        .mods = mods,
        .wrap = .none,
    });
    if (options.trailing_icon != .none) {
        _ = try element.label(ctx, src, options.trailing_icon.glyph(), .{
            .key = .{ .text = "trailing" },
            .color = resolved.text(),
            .opacity = resolved.look.text_opacity,
            .icon = options.trailing_icon,
            .icon_size = icon_size,
            .wrap = .none,
        });
    }
    ctx.close();
    if (inert) std.debug.assert(!hit.fired());
    return hit.fired();
}

pub const IconOnlyOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    variant: Variant = .icon,
    size: ControlSize = .default,
    /// Null: the name of the icon.
    accessible_label: ?[]const u8 = null,
    /// Shown after a hover delay; empty: no tooltip.
    tooltip_text: []const u8 = "",
    on: bool = false,
    disabled: bool = false,
    tab_index: u16 = 0,
    /// Optional hit from a caller that manages focus. Its ID must be registered in this scope
    /// by `ctx.make_id`; the button does not read events or use `key` in this case.
    interaction: ?element.Interaction = null,
};

/// A square button with an icon. True on a click and on Enter or Space while it holds the
/// focus.
pub fn icon_only(
    ctx: *Context,
    src: SourceLocation,
    icon: command.Icon,
    options: IconOnlyOptions,
) Error!bool {
    std.debug.assert(icon != .none);
    const hit = try interaction_of(ctx, src, options.key, options.interaction, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    const id = hit.id;
    const states = hit.states(options.on, options.disabled);
    const resolved = try element.resolve_hover(ctx, src, id, options.variant.style(), states);
    try element.styled_open(ctx, id, resolved, frame_options(ctx, .{
        .size = options.size,
        .tag = options.tag,
        .accessible_label = options.accessible_label orelse @tagName(icon),
        .width = .fit,
        .square = true,
    }));
    try tooltip.Tooltip.new(id).text(options.tooltip_text).side(.below).show(ctx);
    _ = try element.label(ctx, src, icon.glyph(), .{
        .color = resolved.text(),
        .opacity = resolved.look.text_opacity,
        .mods = resolved.focus_mark(&ctx.metrics),
        .icon = icon,
        .icon_size = progress.icon_size_of(options.size),
        .wrap = .none,
    });
    ctx.close();
    return hit.fired();
}

fn interaction_of(
    ctx: *Context,
    src: SourceLocation,
    key: Key,
    supplied: ?element.Interaction,
    options: element.InteractOptions,
) Error!element.Interaction {
    if (supplied) |hit| {
        const decl = ctx.ids.get(hit.id) orelse unreachable;
        std.debug.assert(decl.parent == (ctx.scope.getLastOrNull() orelse .none));
        return if (options.disabled) .{ .id = hit.id } else hit;
    }
    const id = try ctx.make_id(src, key);
    return element.interact(ctx, src, id, options);
}

const Frame = struct {
    size: ControlSize,
    tag: []const u8,
    accessible_label: []const u8,
    width: element.Sizing,
    /// Resting border added to side padding in pixels so framed and frameless buttons share the
    /// same clear inset inside their visible edge.
    resting_border: metrics.BorderKind = .none,
    /// As wide as high, with no side padding.
    square: bool,
};

/// The box of a button: the control height in pixels (one line of content in cells), the side
/// padding by size, the content centered. The frame overlays the edge in pixels, so the focus
/// ring never moves the content.
fn frame_options(ctx: *const Context, frame: Frame) element.BoxOptions {
    const height = ctx.metrics.control_height(frame.size);
    const pixel = ctx.metrics.unit == .pixel;
    const padding_x: metrics.Space = switch (frame.size) {
        .compact, .default => .sm,
        .medium, .large => .md,
    };
    return .{
        .tag = frame.tag,
        .semantic = .button,
        .accessible_label = frame.accessible_label,
        .width = if (frame.square and pixel) .{ .fixed = height } else frame.width,
        .height = if (pixel) .{ .fixed = height } else .fit,
        .padding = if (pixel) .none else .xs,
        .padding_x = if (frame.square) null else padding_x,
        .pad_border_x = if (frame.square) .none else frame.resting_border,
        .gap = .xs,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    };
}
