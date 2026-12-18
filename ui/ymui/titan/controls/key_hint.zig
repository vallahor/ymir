//! KeyHint: a key name in a small cap (a digit, Enter, Cmd+K): the chip look of a badge with
//! mono text. `disabled` gives the faint look. In cells the raised fill alone marks the cap.

const std = @import("std");
const badge = @import("../content/badges.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const SourceLocation = std.builtin.SourceLocation;

/// The look of `put`.
pub const Look = struct {
    tag: []const u8 = "",
    disabled: bool = false,
};

/// The cap of the key `name`.
pub fn new(name: []const u8) Element {
    std.debug.assert(name.len > 0);
    return elements.widget(.{ .lower = lower, .data = 0 }).label(name);
}

/// `new` in begin/end code, with the id that `src` gives a box there.
pub fn put(ctx: *Context, comptime src: SourceLocation, name: []const u8, look: Look) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, new(name).tag(look.tag).disabled(look.disabled).at(src));
}

fn lower(ctx: *Context, window: *Window, id: id_file.Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    var look = badge.chip_look(ctx, meta.disabled);
    look.radius = .chip;
    try element.styled_open(ctx, id, look, .{
        .tag = meta.tag,
        .semantic = .text,
        .accessible_label = meta.label,
        .height = badge.chip_height(ctx),
        .padding_x = if (ctx.metrics.unit == .pixel) .sm else .xs,
        .align_y = .center,
        .overlay_border = true,
    });
    _ = try element.label(ctx, @src(), meta.label, .{
        .role = .mono,
        .color = look.text(),
        .wrap = .none,
    });
    ctx.close();
}
