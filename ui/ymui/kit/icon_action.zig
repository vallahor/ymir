//! IconAction: a square button with one icon, often shown on a row under the pointer: the
//! icon is muted at rest and strong with a fill under the pointer. A caller that reads the
//! input itself (`element.interact`) before its row makes the action take the click first.

const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const Icon = @import("../components.zig").Icon;

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const SourceLocation = std.builtin.SourceLocation;

/// A square `side` wide with `icon` in its middle, in the state of `hit`.
pub fn new(id: id_file.Id, hit: element.Interaction, icon: command.Icon, side: f32) Element {
    const color: command.ColorToken = if (hit.hovered) .strong else .muted;
    return elements.div().with_id(id).hit(hit).semantic(.button)
        .w(.{ .fixed = side }).h(.{ .fixed = side }).justify_center().items_center()
        .bg(if (hit.hovered) .hover else .none).rounded(.round)
        .child(Icon.new(icon).icon_size(.medium).text_color(color));
}

/// What `put` draws besides the icon and its input.
pub const Look = struct {
    side: f32,
    tag: []const u8,
    /// The tooltip above it; none when empty.
    tip: []const u8 = "",
};

/// `new` in begin/end code.
pub fn put(
    ctx: *Context,
    id: id_file.Id,
    hit: element.Interaction,
    icon: command.Icon,
    look: Look,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const action = new(id, hit, icon, look.side).tag(look.tag);
    try tree.lower(ctx, action.tooltip_with(look.tip, .{ .side = .above }));
}

/// `put` that reads its own input, with the id that `src` gives; true when it fired.
pub fn button(
    ctx: *Context,
    comptime src: SourceLocation,
    icon: command.Icon,
    look: Look,
) Error!bool {
    const id = try ctx.make_id(src, .none);
    const hit = try element.interact(ctx, src, id, .{ .tab = null });
    try put(ctx, id, hit, icon, look);
    return hit.fired();
}
