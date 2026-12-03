//! Small status labels: a badge (a pill with a tone) and a key cap (`kbd`). Both use the chip
//! look; neither takes events or a tab stop.

const std = @import("std");
const IconButton = @import("kit/icon_button.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const ColorToken = command.ColorToken;
const SourceLocation = std.lang.SourceLocation;

/// The meaning of a badge or a progress bar; each tone but `neutral` is a theme token.
pub const Tone = enum(u8) { neutral, accent, success, warning, danger };

/// The color token of a tone: `neutral` is muted.
pub fn tone_color(tone: Tone) ColorToken {
    return switch (tone) {
        .neutral => .muted,
        .accent => .accent,
        .success => .success,
        .warning => .warning,
        .danger => .danger,
    };
}

pub const BadgeOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    tone: Tone = .neutral,
    /// The faint look.
    disabled: bool = false,
};

/// A pill with a short status text. `neutral` has the chip look; the other tones color the
/// text and the thin frame with their token over the raised fill.
pub fn badge(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    options: BadgeOptions,
) Error!void {
    std.debug.assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    var look = chip_look(ctx, options.disabled);
    if (options.tone != .neutral and !options.disabled) {
        look.look.text = tone_color(options.tone);
        look.look.border = tone_color(options.tone);
    }
    look.radius = .pill;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .status,
        .accessible_label = text,
        .height = chip_height(ctx),
        .padding_x = .sm,
        .align_y = .center,
        .overlay_border = true,
    });
    _ = try element.label(ctx, src, text, .{ .role = .small, .color = look.text(), .wrap = .none });
    ctx.close();
}

pub const KbdOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// The faint look.
    disabled: bool = false,
};

/// A key cap: the chip look with mono text, for a shortcut such as "Cmd+K".
pub fn kbd(ctx: *Context, src: SourceLocation, text: []const u8, options: KbdOptions) Error!void {
    std.debug.assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    var look = chip_look(ctx, options.disabled);
    look.radius = .chip;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .text,
        .accessible_label = text,
        .height = chip_height(ctx),
        .padding_x = .xs,
        .align_y = .center,
        .overlay_border = true,
    });
    _ = try element.label(ctx, src, text, .{ .role = .mono, .color = look.text(), .wrap = .none });
    ctx.close();
}

/// The chip look. A frame takes a whole cell on each side in a terminal: there the raised fill
/// alone marks the chip, so it stays one line high.
fn chip_look(ctx: *const Context, disabled: bool) element.Resolved {
    var look = element.resolve(ctx, .chip, .none, .{ .disabled = disabled });
    if (ctx.metrics.unit == .cell) look.border = .none;
    return look;
}

/// A chip is as high as a compact control in pixels and one line in cells.
fn chip_height(ctx: *const Context) element.Sizing {
    return switch (ctx.metrics.unit) {
        .cell => .fit,
        .pixel => .{ .fixed = ctx.metrics.control_height(.compact) },
    };
}

pub const TagOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    tone: Tone = .neutral,
    disabled: bool = false,
    tab_index: u16 = 0,
    removable: bool = true,
    remove_tag: []const u8 = "",
    remove_label: []const u8 = "Remove tag",
};

const TAG_REMOVE_KEY: Key = .{ .number = 1 };

/// The close button's focus target before the tag is drawn.
pub fn tag_remove_id(parent: id_file.Id, src: SourceLocation, key: Key) id_file.Id {
    const tag_id = id_file.make(parent, src, key);
    return id_file.make(tag_id, src, TAG_REMOVE_KEY);
}

/// A chip whose close button requests removal. The caller owns the tag and removes it.
pub fn tag(ctx: *Context, src: SourceLocation, text: []const u8, options: TagOptions) Error!bool {
    std.debug.assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    var look = chip_look(ctx, options.disabled);
    if (options.tone != .neutral and !options.disabled) {
        look.look.text = tone_color(options.tone);
        look.look.border = tone_color(options.tone);
    }
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = text,
        .height = chip_height(ctx),
        .padding_x = .sm,
        .align_y = .center,
        .overlay_border = true,
        .gap = .xs,
    });
    defer ctx.close();
    _ = try element.label(ctx, src, text, .{ .role = .small, .color = look.text(), .wrap = .none });
    if (!options.removable) return false;
    return IconButton.button(ctx, src, .close, .{
        .key = TAG_REMOVE_KEY,
        .tag = options.remove_tag,
        .size = .compact,
        .accessible_label = options.remove_label,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
}
