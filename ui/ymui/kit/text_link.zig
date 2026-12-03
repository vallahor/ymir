//! TextLink: a small text button (Show more, Show less): muted, strong with a raised fill
//! under the pointer.

const elements = @import("../elements.zig");
const metrics = @import("../metrics.zig");

const Element = elements.Element;

/// A link around the text element `label`; the caller adds `tag` and `on_click`.
pub fn new(label: Element) Element {
    const cells = elements.active_window().context().metrics.unit == .cell;
    const pad: metrics.Space = if (cells) .none else .xs;
    return elements.div().semantic(.button).p(pad).rounded(.round).items_center()
        .text_color(.muted).hover(.{ .bg = .raised, .text = .strong })
        .child(label.text_role(.small).whitespace_nowrap());
}
