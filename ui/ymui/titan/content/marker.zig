//! Inline status markers and a highlight slot for caller-drawn text or controls.
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const command = @import("ymui").command;
const badge = @import("badges.zig");
const Key = @import("ymui").id.Key;
const Id = @import("ymui").id.Id;

pub const Tone = badge.Tone;
pub const Variant = enum { plain, separator, border };

pub const MarkerOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    tone: Tone = .neutral,
    variant: Variant = .plain,
    alignment: element.Align = .start,
    dot: bool = true,
    icon: command.Icon = .none,
    loading: bool = false,
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub fn marker(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    text: []const u8,
    options: MarkerOptions,
) context.Error!void {
    _ = try marker_begin(ctx, src, text, options);
    marker_end(ctx);
}

/// Open the inline highlight slot. Add controls or other content after the label if needed.
pub fn marker_begin(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    text: []const u8,
    options: MarkerOptions,
) context.Error!Id {
    const color = if (options.disabled) .faint else badge.tone_color(options.tone);
    const id = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .status,
        .accessible_label = text,
        .width = if (options.variant == .separator) .grow else .fit,
        .gap = .sm,
        .align_x = options.alignment,
        .align_y = .center,
        .fill = if (options.variant == .border) .raised else .none,
        .padding_x = if (options.variant == .border) .sm else .none,
        .border = if (options.variant == .plain) .none else .thin,
        .border_color = color,
        .border_sides = if (options.variant == .separator) .{ .bottom = true } else .all,
        .overlay_border = true,
        .radius = if (options.variant == .border) .chip else .none,
    });
    errdefer element.box_end(ctx);
    const icon: command.Icon = if (options.loading) .loader_circle else if (options.icon != .none)
        options.icon
    else if (options.dot) .circle_dot else .none;
    if (icon != .none) _ = try element.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .color = color,
        .role = .small,
        .wrap = .none,
    });
    if (text.len != 0) _ = try element.label(ctx, @src(), text, .{
        .color = color,
        .role = .small,
        .wrap = .none,
    });
    return id;
}

pub fn marker_end(ctx: *context.Context) void {
    element.box_end(ctx);
}
