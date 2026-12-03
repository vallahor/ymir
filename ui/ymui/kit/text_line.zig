//! TextLine: a line of a fixed height across its parent, with one text centered on its cross
//! axis. A caller clips it (`overflow_x_hidden`), pads it or gives it another width.

const elements = @import("../elements.zig");

const Element = elements.Element;

/// `text` in a line `height` high that fills the width of its parent.
pub fn new(text: Element, height: f32) Element {
    return elements.div().w(.grow).h(.{ .fixed = height }).items_center().child(text);
}
