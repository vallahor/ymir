//! A text or icon button with an on look.

const std = @import("std");
const Button = @import("kit_button.zig");
const IconButton = @import("icon_button.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const Key = @import("ymui").id.Key;
const metrics = @import("ymui").metrics;

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Face = union(enum) {
    text: []const u8,
    icon: struct { glyph: command.Icon, label: []const u8 },
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    variant: Button.Variant = .subtle,
    size: metrics.ControlSize = .default,
};

/// Changes `on` on click, Enter or Space. An icon face has an accessible name.
pub fn toggle_button(
    ctx: *Context,
    src: SourceLocation,
    face: Face,
    on: *bool,
    options: Options,
) Error!bool {
    const fired = try draw(ctx, src, face, on.*, options);
    if (fired) {
        on.* = !on.*;
        ctx.refresh(src);
    }
    return fired;
}

fn draw(ctx: *Context, src: SourceLocation, face: Face, on: bool, options: Options) Error!bool {
    return switch (face) {
        .text => |label| Button.draw(ctx, src, label, .{
            .key = options.key,
            .tag = options.tag,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
            .variant = options.variant,
            .size = options.size,
            .on = on,
        }),
        .icon => |icon| IconButton.button(ctx, src, icon.glyph, .{
            .key = options.key,
            .tag = options.tag,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
            .variant = options.variant,
            .size = options.size,
            .accessible_label = icon.label,
            .on = on,
        }),
    };
}
