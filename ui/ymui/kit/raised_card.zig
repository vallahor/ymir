//! RaisedCard: a full-width column on the raised fill with a thin round border, for one record
//! in a list of records (a Nets place, transition or replay snapshot).

const elements = @import("../elements.zig");

const Element = elements.Element;

/// The card; the caller adds the id, the tag and the children.
pub fn new() Element {
    return elements.div().flex_col().w(.grow).p(.sm).gap(.xs).bg(.raised).border(.thin)
        .rounded(.round);
}
