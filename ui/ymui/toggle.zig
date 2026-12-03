//! Text or icon buttons with an on look, alone or in a group.

const std = @import("std");
const Button = @import("kit/button.zig");
const IconButton = @import("kit/icon_button.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const Key = @import("id.zig").Key;
const metrics = @import("metrics.zig");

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

pub const ITEMS_MAX = 32;

pub const Item = struct {
    face: Face,
    tag: []const u8 = "",
    disabled: bool = false,
};

/// The index or bit position is the item's position in the slice. Single selection can
/// start empty; activating the selected item leaves it selected.
pub const Selection = union(enum) {
    single: ?u5,
    multiple: u32,

    pub fn contains(selection: Selection, index: u5) bool {
        return switch (selection) {
            .single => |selected| selected == index,
            .multiple => |bits| bits & mask(index) != 0,
        };
    }

    fn mask(index: u5) u32 {
        return @as(u32, 1) << index;
    }
};

/// Each enabled item is a tab stop. Returns true only when the selection changes.
pub fn toggle_group(
    ctx: *Context,
    src: SourceLocation,
    selection: *Selection,
    items: []const Item,
    options: Options,
) Error!bool {
    std.debug.assert(items.len <= ITEMS_MAX);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .gap = .xs,
    });
    defer element.box_end(ctx);

    var changed = false;
    for (items, 0..) |item, number| {
        const index: u5 = @intCast(number);
        const on = selection.contains(index);
        var child = options;
        child.key = .{ .number = number };
        child.tag = item.tag;
        child.disabled = options.disabled or item.disabled;
        if (!try draw(ctx, src, item.face, on, child)) continue;
        switch (selection.*) {
            .single => {
                if (on) continue;
                selection.* = .{ .single = index };
            },
            .multiple => |*bits| bits.* ^= Selection.mask(index),
        }
        changed = true;
    }
    if (changed) ctx.refresh(src);
    return changed;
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
