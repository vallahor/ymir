//! DialogHeader: the title row of a modal card. The bold title sits at the left and clips to the
//! space it has; the close button (Close (Esc)) sits at the right, md apart. `body` is the
//! column under the row, toolbar_pad below it. The save layout, End session and subagent cleanup
//! dialogs open with them.
// The close button keeps the reference's place: src/gui/app_dialogs.odin:267 (modal_close_btn).

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const IconButton = @import("../controls/icon_button.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const SourceLocation = std.lang.SourceLocation;

pub const Look = struct {
    /// The inner width of the card: a wrapped body needs a fixed one.
    width: element.Sizing = .grow,
    title_tag: []const u8 = "",
    close_tag: []const u8 = "",
    /// The accessible name of the close button of `show`; it names the dialog.
    close_label: []const u8 = CLOSE_LABEL,
};

const CLOSE_TOOLTIP = "Close (Esc)";
const CLOSE_LABEL = "Close";

/// The row with its title; the caller adds the close button (`close`).
pub fn new(title: []const u8, look: Look) Element {
    var text = elements.text(title).text_role(.bold).text_color(.strong);
    if (look.title_tag.len > 0) text = text.tag(look.title_tag);
    return elements.div().w(look.width).items_center().gap(.md)
        .child(elements.div().flex_col().w(.grow).overflow_x_hidden().child(text));
}

/// The close button of the row, as an element with its own listener.
pub fn close(name: []const u8) Element {
    return IconButton.new(name, .close).tooltip(CLOSE_TOOLTIP)
        .accessible_label(CLOSE_LABEL);
}

/// The column under the row: its parts sm apart, toolbar_pad below the title.
pub fn body(width: element.Sizing) Element {
    return elements.div().flex_col().w(width).gap(.sm).pt(.toolbar_pad);
}

/// The row in begin/end code, with the id that `src` gives a box there; true when the close
/// button fired.
pub fn show(ctx: *Context, comptime src: SourceLocation, title: []const u8, look: Look) Error!bool {
    const row = try elements.open(ctx).begin_and_close(ctx, new(title, look).at(src));
    defer row.end(ctx);
    return IconButton.button(ctx, @src(), .close, .{
        .tag = look.close_tag,
        .tooltip_text = CLOSE_TOOLTIP,
        .accessible_label = look.close_label,
    });
}
