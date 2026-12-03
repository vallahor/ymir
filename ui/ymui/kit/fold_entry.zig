//! FoldEntry: a list entry that opens in place: a full-width column of its head (a row
//! button) and, while open, an `actions` row under it, xs apart. A Git branch, commit or
//! stash and a jj bookmark or operation draw in it.

const elements = @import("../elements.zig");

const Element = elements.Element;

/// The entry column; the caller adds the id, the head and, when open, `actions()`.
pub fn new() Element {
    return elements.div().flex_col().w(.grow).gap(.xs);
}

/// The row of the open entry's buttons: full width, sm in from the leading edge, xs apart.
pub fn actions() Element {
    return elements.div().w(.grow).px(.sm).gap(.xs);
}
