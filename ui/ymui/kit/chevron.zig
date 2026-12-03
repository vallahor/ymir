//! Chevron: the mark of a fold, down while the fold is open and right while it is closed.
//! `new` is an `Icon` element: its color, role and size methods apply. `put` draws it in
//! begin/end code at the normal icon size, muted unless the look gives a color.

const std = @import("std");
const command = @import("../command.zig");
const components = @import("../components.zig");
const context = @import("../context.zig");
const elements = @import("../elements.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const SourceLocation = std.builtin.SourceLocation;

/// The look of `put`. A tag makes the chevron a click target: `Context.find_tag` gives it.
pub const Look = struct {
    color: command.ColorToken = .muted,
    tag: []const u8 = "",
};

/// The icon family of the glyph: the sidebar draws its folds with octicons.
pub const Set = enum { lucide, octicon };

/// The glyph of a fold that is `open`.
pub fn icon_of(open: bool) command.Icon {
    return icon_in(.lucide, open);
}

/// The glyph of a fold that is `open`, in `set`.
pub fn icon_in(set: Set, open: bool) command.Icon {
    return switch (set) {
        .lucide => if (open) .chevron_down else .chevron_right,
        .octicon => if (open) .oct_chevron_down else .oct_chevron_right,
    };
}

/// The chevron of a fold that is `open`.
pub fn new(open: bool) Element {
    return components.Icon.new(icon_of(open));
}

/// `new` in begin/end code, with the id that `src` gives a box there.
pub fn put(ctx: *Context, comptime src: SourceLocation, open: bool, look: Look) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const chevron = new(open).text_color(look.color).icon_size(.normal).tag(look.tag);
    try tree.lower(ctx, chevron.at(src));
}
