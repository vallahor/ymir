//! A checkbox: a 16 px box (or "[x]" in cells) and its label, one pointer and keyboard target.
//! A click on the box or the label, Enter or Space toggles the value. A mixed box shows a minus
//! bar ("[-]"); a toggle from mixed checks it, and the caller clears `mixed`.

const std = @import("std");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

pub const CheckboxOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    /// Some of the values under it are on: the box shows a minus bar.
    mixed: bool = false,
    /// The value is not valid: the box shows the error border.
    invalid: bool = false,
};

/// The side of the box in pixels at scale 1, and of the minus bar.
const BOX_PIXELS: f32 = 16;
const BAR_WIDTH_PIXELS: f32 = 8;
const BAR_HEIGHT_PIXELS: f32 = 2;

/// The text of the box in a terminal.
pub fn cell_text(checked: bool, mixed: bool) []const u8 {
    if (mixed) return "[-]";
    return if (checked) "[x]" else "[ ]";
}

/// A checkbox with `text` on its right. True when the value toggled.
pub fn checkbox(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    checked: *bool,
    options: CheckboxOptions,
) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    const toggled = hit.fired();
    if (toggled) checked.* = if (options.mixed) true else !checked.*;
    std.debug.assert(!(toggled and options.disabled));
    const mixed = options.mixed and !toggled;
    var states = hit.states(checked.* or mixed, options.disabled);
    states.invalid = options.invalid;
    const look = element.resolve(ctx, .check, .none, states);
    const pixel = ctx.metrics.unit == .pixel;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .checkbox,
        .accessible_label = text,
        .states = states,
        .align_y = .center,
        .gap = .sm,
    });
    // A cell has no room for a ring: the label is underlined after Tab.
    const ring_mark: @import("metrics.zig").Modifiers = .{ .underline = !pixel and hit.ring };
    if (pixel) {
        const scale = ctx.metrics.line / 20;
        const side: element.Sizing = .{ .fixed = BOX_PIXELS * scale };
        const box_id = try ctx.make_id(src, .{ .text = "box" });
        try element.styled_open(ctx, box_id, look, .{
            .width = side,
            .height = side,
            .align_x = .center,
            .align_y = .center,
            .overlay_border = true,
        });
        if (mixed) {
            _ = try element.box_begin(ctx, @src(), .{
                .width = .{ .fixed = BAR_WIDTH_PIXELS * scale },
                .height = .{ .fixed = @max(1, BAR_HEIGHT_PIXELS * scale) },
                .fill = look.text(),
            });
            ctx.close();
        } else if (checked.*) {
            _ = try element.label(ctx, @src(), command.Icon.check.glyph(), .{
                .icon = .check,
                .icon_size = .small,
                .color = look.text(),
                .wrap = .none,
            });
        }
        ctx.close();
    } else {
        _ = try element.label(ctx, @src(), cell_text(checked.*, mixed), .{
            // The style's invalid border color marks the brackets: a cell has no border.
            .color = if (options.invalid and !options.disabled) look.look.border else look.text(),
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, src, text, .{
        .color = if (options.disabled) .faint else .text,
        .mods = ring_mark,
        .wrap = .none,
    });
    ctx.close();
    return toggled;
}
