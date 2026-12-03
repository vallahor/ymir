//! TabBody: the body column of a panel tab: full width, sm in from the pane on each side, its
//! parts sm apart. The Git and jj panel tabs (Status, Files, Branches, Stash, Bookmarks,
//! Operations) draw in it.

const elements = @import("../elements.zig");

const Element = elements.Element;

/// The column; the caller adds the id, the tag and the children.
pub fn new() Element {
    return elements.div().flex_col().w(.grow).p(.sm).gap(.sm);
}
