//! ButtonBar: a full-width row whose items sit sm apart in its middle, on both axes: the
//! start view's chips and its Start chat / Start worktree pair.

const elements = @import("../elements.zig");

const Element = elements.Element;

/// The row; the caller adds the id, the tag and the buttons.
pub fn new() Element {
    return elements.div().w(.grow).gap(.sm).justify_center().items_center();
}
