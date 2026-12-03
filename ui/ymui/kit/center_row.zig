//! CenterRow: a full-width row whose items sit on one center line, xs apart: a title with its
//! badges, a bar of small buttons.

const elements = @import("../elements.zig");

const Element = elements.Element;

/// The row; the caller adds the id, the tag and the children.
pub fn new() Element {
    return elements.div().w(.grow).gap(.xs).items_center();
}
