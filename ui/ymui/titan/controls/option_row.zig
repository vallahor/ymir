//! OptionRow: one answer choice of a question card: the key hint that picks it, its label and
//! its description, on one line or the description under the label. A picked or keyed row
//! fills in `.selection`, a row under the pointer in `.hover`; picked or hot makes the label
//! strong. The row is a div: `Tree.begin` keeps it open for the caller's chips and badges.

const std = @import("std");
const command = @import("ymui").command;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const KeyHint = @import("key_hint.zig");

const ColorToken = command.ColorToken;
const Element = elements.Element;
const div = elements.div;

pub const Look = struct {
    /// The key that picks the row; none when empty.
    hint: []const u8 = "",
    label: []const u8,
    description: []const u8 = "",
    /// The description beside the label on one line; else both wrap, one under the other.
    one_line: bool = true,
    picked: bool = false,
    /// The keyboard's row.
    keyed: bool = false,
    /// The row under the pointer.
    hot: bool = false,
    /// Workbench v2 framed option card (`.ask-opt` with 1px border & calm surface).
    framed: bool = false,
};

pub fn new(look: Look) Element {
    std.debug.assert(look.label.len > 0);

    const fill: ColorToken = if (look.framed)
        (if (look.picked)
            .text_selection
        else if (look.keyed)
            .selection
        else if (look.hot)
            .hover
        else
            .bubble)
    else if (look.picked or look.keyed)
        .selection
    else if (look.hot)
        .hover
    else
        .none;
    const hint = if (look.hint.len > 0)
        (if (look.picked) KeyHint.new_picked(look.hint) else KeyHint.new(look.hint))
    else
        .none;
    var row = div().flex_row().w(.grow).px(.md).py(.sm).gap(.sm).bg(fill).rounded(.round);
    if (look.framed) {
        const border_tok: ColorToken = if (look.picked or look.keyed)
            .border_focus
        else if (look.hot)
            .border
        else
            .border_variant;
        row = row.border(.thin).border_color(border_tok).overlay_border();
    }
    const aligned = if (look.one_line) row.items_center() else row.items_start();
    return aligned.child(hint).child(texts(look));
}

/// The label and the description, in a row on one line or in a column.
fn texts(look: Look) Element {
    const ink: ColorToken = if (look.picked or look.hot) .strong else .text;
    const wrap: element.Wrap = if (look.one_line) .none else .words;
    const label = elements.text(look.label).text_color(ink).wrap(wrap);
    const description = if (look.description.len > 0)
        elements.text(look.description).text_role(.small).text_color(.muted).wrap(wrap)
    else
        .none;
    const box = if (look.one_line) div().flex_row().gap(.sm).items_center() else div().flex_col();
    return box.w(.grow).child(label).child(description);
}
