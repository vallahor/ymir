//! A menu that a right press or Shift+F10 opens on its target, at the pointer; or that the
//! caller opens at a point. The rows, keys and cards are those of `Menu`.

const std = @import("std");
const context = @import("../context.zig");
const id_file = @import("../id.zig");
const metrics = @import("../metrics.zig");
const Menu = @import("menu.zig");

const ContextMenu = @This();

menu: Menu = .{},
point: ?metrics.Point = null,

pub fn new() ContextMenu {
    return .{};
}

pub fn key(context_menu: ContextMenu, value: id_file.Key) ContextMenu {
    var next = context_menu;
    next.menu = next.menu.key(value);
    return next;
}

pub fn tag(context_menu: ContextMenu, value: []const u8) ContextMenu {
    var next = context_menu;
    next.menu = next.menu.tag(value);
    return next;
}

pub fn disabled(context_menu: ContextMenu, value: bool) ContextMenu {
    var next = context_menu;
    next.menu = next.menu.disabled(value);
    return next;
}

/// In frame units. Null: the widest row.
pub fn width(context_menu: ContextMenu, value: ?f32) ContextMenu {
    var next = context_menu;
    next.menu = next.menu.width(value);
    return next;
}

/// Opens the menu at `value` (window coordinates) when the caller sets `open`: a menu that
/// the caller's own right-press handling opens.
pub fn at(context_menu: ContextMenu, value: ?metrics.Point) ContextMenu {
    var next = context_menu;
    next.point = value;
    return next;
}

/// `target` is the box that takes the right press and Shift+F10; `.none` with `at` opens only
/// at the point. Call it every frame, also when closed.
pub fn show(
    context_menu: ContextMenu,
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    target: id_file.Id,
    open: *bool,
    items: []const Menu.Item,
) context.Error!Menu.Result {
    return context_menu.menu.show_context(ctx, src, target, open, items, context_menu.point);
}
