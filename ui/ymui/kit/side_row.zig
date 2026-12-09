//! SideRow: a row of a sidebar list (a project header, a session, a subagent). It shows a pill
//! under the pointer and on the selected row; its children are the caller's: an `icon`, a
//! `label` that takes the room left and a trailing `meta`. The caller reads the row's input
//! first (`element.interact`), so that an action in the row takes its click before the row,
//! and `right_press` is the hook of the row's menu.
//! `SideRow.new(id, hit, .{ .height = 30, .hot = hit.hovered }).tag("session_0")
//!     .child(SideRow.icon(.circle, 16, .muted)).child(SideRow.label(title, .medium, .text))`

const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const metrics = @import("../metrics.zig");
const IconTile = @import("icon_tile.zig");

const assert = std.debug.assert;
const ColorToken = command.ColorToken;
const Context = context.Context;
const Element = elements.Element;

/// The state of a row's pill.
pub const Look = struct {
    /// The row's height in the frame's unit.
    height: f32,
    /// The pointer is on the row, or the row is dragged.
    hot: bool = false,
    /// The keyboard cursor: a raised fill over the hot fill.
    cursor: bool = false,
    /// The open row: the selection fill over the others.
    selected: bool = false,
};

/// The fill of a row: the selection, then the cursor, then `hot_fill` on a hot row.
pub fn fill(look: Look, hot_fill: ColorToken) ColorToken {
    if (look.selected) return .selection;
    if (look.cursor) return .raised;
    return if (look.hot) hot_fill else .none;
}

/// A list row under `id`, in the state of `hit`: the hover fill when hot, round corners.
pub fn new(id: id_file.Id, hit: element.Interaction, look: Look) Element {
    assert(look.height > 0);
    return elements.div().with_id(id).hit(hit).w(.{ .percent = 1 }).h(.{ .fixed = look.height })
        .items_center().bg(fill(look, .hover)).rounded(.round);
}

/// A group header under `id`: a button with the raised fill when hot, card corners and the
/// row gap between its children; in pixels its children sit inside insets.
pub fn header(id: id_file.Id, hit: element.Interaction, look: Look) Element {
    assert(look.height > 0);
    const row = elements.div().with_id(id).hit(hit).semantic(.button).w(.{ .percent = 1 })
        .h(.{ .fixed = look.height }).gap(.row_gap).items_center().bg(fill(look, .raised))
        .rounded(.card);
    if (elements.active_window().context().metrics.unit == .pixel) return row.pl(.row_gap).pr(.md);
    return row;
}

/// The status or kind mark of a row: `name` in the middle of a square `side` wide.
pub fn icon(name: command.Icon, side: f32, color: ColorToken) Element {
    return IconTile.new(name, side).text_color(color);
}

/// The row's label in `role`: it takes the room that the other children leave and cuts what
/// does not fit.
pub fn label(text: []const u8, role: metrics.TextRole, color: ColorToken) Element {
    return elements.div().w(.grow).overflow_x_hidden().child(meta(text, color).text_role(role));
}

/// A small text on one line: an age, a time, a short name.
pub fn meta(text: []const u8, color: ColorToken) Element {
    return elements.text(text).text_role(.small).text_color(color).whitespace_nowrap();
}

/// The point of a right press on the row of `hit` in this frame, which the row takes; null
/// without one. The row's menu opens there.
pub fn right_press(ctx: *Context, hit: element.Interaction) ?metrics.Point {
    const target = hit.target orelse return null;
    for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .right or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, @src());
        return mouse.position;
    }
    return null;
}
