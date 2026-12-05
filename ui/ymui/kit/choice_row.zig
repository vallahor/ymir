//! ChoiceRow: one choice of an anchored menu: a full-width row of a fixed height, its content
//! centered on one line and clipped at the right. The row under the pointer fills in `.hover`,
//! the keyboard's row in `.selection`; the pointer wins. The row is a div: chain `.with_id`,
//! `.tag` and the children.

const std = @import("std");
const command = @import("../command.zig");
const elements = @import("../elements.zig");

const ColorToken = command.ColorToken;
const Element = elements.Element;
const div = elements.div;

pub const Look = struct {
    height: f32,
    /// The row under the pointer.
    hot: bool = false,
    /// The keyboard's row.
    keyed: bool = false,
};

pub fn new(look: Look) Element {
    std.debug.assert(look.height > 0);
    const fill: ColorToken = if (look.hot) .hover else if (look.keyed) .selection else .none;
    return div().semantic(.list_item).w(.grow).h(.{ .fixed = look.height }).items_center()
        .gap(.sm).px(.sm).overflow_x_hidden().bg(fill).rounded(.round);
}
