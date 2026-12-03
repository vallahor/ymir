//! IconTile: a fixed square with one icon in its middle, the leading or trailing mark of a
//! list row. The color comes from `text_color` (`.text` without one); `icon_size` changes the
//! glyph size (`.medium` without one). `lane` is a tile as tall as its row and half again as
//! wide as its normal-size glyph, the leading mark of a timeline row.

const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const SourceLocation = std.builtin.SourceLocation;

const Slot = struct {
    side: f32,
    ink: ?command.Rgba,
    lane: bool = false,
};

/// A square `side` wide with `icon` in its middle.
pub fn new(icon: command.Icon, side: f32) Element {
    return inked(icon, side, null);
}

/// `new` with an ink that replaces the color token (a blend that no token names).
pub fn inked(icon: command.Icon, side: f32, ink: ?command.Rgba) Element {
    const window = elements.active_window();
    const index = window.alloc_slot(Slot, .{ .side = side, .ink = ink }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index }).icon(icon);
}

/// A lane as tall as its row with `icon` in its middle: in pixels 1.5 glyphs wide, so the
/// glyph keeps a quarter of its side free on each side; in cells one cell.
pub fn lane(icon: command.Icon) Element {
    const window = elements.active_window();
    const slot: Slot = .{ .side = 0, .ink = null, .lane = true };
    const index = window.alloc_slot(Slot, slot) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index }).icon(icon);
}

/// `lane` in `color` in begin/end code; the id is the lane's box, a click target.
pub fn put_lane(
    ctx: *Context,
    comptime src: SourceLocation,
    icon: command.Icon,
    color: command.ColorToken,
) Error!id_file.Id {
    var tree = elements.open(ctx);
    defer tree.close();
    return tree.lower_id(ctx, lane(icon).text_color(color).at(src));
}

/// `inked` in `color` in begin/end code, with the id that `src` gives a box there.
pub fn put(
    ctx: *Context,
    comptime src: SourceLocation,
    icon: command.Icon,
    side: f32,
    color: command.ColorToken,
    ink: ?command.Rgba,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, inked(icon, side, ink).text_color(color).at(src));
}

fn lower(ctx: *Context, window: *Window, id: id_file.Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(Slot, window.widget_of(node).data);
    if (slot.lane) {
        const glyph = meta.icon.side(&ctx.metrics);
        const width = if (ctx.metrics.unit == .pixel) glyph * 1.5 else glyph;
        try element.box_open(ctx, id, .{
            .tag = meta.tag,
            .width = .{ .fixed = width },
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
        });
    } else {
        try element.box_open(ctx, id, .{
            .tag = meta.tag,
            .width = .{ .fixed = slot.side },
            .height = .{ .fixed = slot.side },
            .align_x = .center,
            .align_y = .center,
        });
    }
    const size_default: command.IconSize = if (slot.lane) .normal else .medium;
    _ = try element.label(ctx, @src(), meta.icon.glyph(), .{
        .icon = meta.icon,
        .icon_size = meta.icon_size orelse size_default,
        .color = if (meta.text_color != .none) meta.text_color else .text,
        .ink_override = slot.ink,
        .wrap = .none,
    });
    element.box_end(ctx);
}
