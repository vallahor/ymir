//! KeyHint: a key name in a small cap (a digit, Enter, Cmd+K): the chip look of a badge with
//! mono text. `disabled` gives the faint look. In cells the raised fill alone marks the cap.

const std = @import("std");
const badge = @import("../content/badges.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const themes = @import("ymui").themes;

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const SourceLocation = std.lang.SourceLocation;
/// The look of `put`.
pub const Look = struct {
    tag: []const u8 = "",
    disabled: bool = false,
    picked: bool = false,
    /// High-contrast shortcut cap styled for placement inside a primary button (spec 1.1).
    on_primary: bool = false,
};

/// The cap of the key `name`.
pub fn new(name: []const u8) Element {
    std.debug.assert(name.len > 0);
    return elements.widget(.{ .lower = lower, .data = 0 }).label(name);
}

/// An inverted key cap for a picked choice.
pub fn new_picked(name: []const u8) Element {
    std.debug.assert(name.len > 0);
    return elements.widget(.{ .lower = lower, .data = 1 }).label(name);
}

/// A high-contrast key cap for a primary button (`btn_primary_kbd_*`, spec 1.1).
pub fn new_on_primary(name: []const u8) Element {
    std.debug.assert(name.len > 0);
    return elements.widget(.{ .lower = lower, .data = 2 }).label(name);
}

/// `new` in begin/end code, with the id that `src` gives a box there.
pub fn put(ctx: *Context, comptime src: SourceLocation, name: []const u8, look: Look) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const el = if (look.on_primary)
        new_on_primary(name)
    else if (look.picked)
        new_picked(name)
    else
        new(name);
    try tree.lower(ctx, el.tag(look.tag).disabled(look.disabled).at(src));
}

fn lower(ctx: *Context, window: *Window, id: id_file.Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const kind = window.widget_of(node).data;
    const picked = kind == 1 and !meta.disabled;
    const on_primary = kind == 2 and !meta.disabled;
    const pixel = ctx.metrics.unit == .pixel;
    var look = badge.chip_look(ctx, meta.disabled);
    look.radius = .chip;
    var border_override: ?@import("ymui").command.Rgba = null;
    var ink_override: ?@import("ymui").command.Rgba = null;
    if (picked) {
        look.look.fill = .text;
        look.look.text = .surface;
        look.border = if (pixel) .thin else .none;
        if (pixel) {
            const sem = themes.tokens_of(&ctx.options.theme);
            look.fill_override = sem.btn_primary_kbd_bg;
            border_override = sem.btn_primary_kbd_border;
            ink_override = sem.btn_primary_kbd_fg;
        }
    } else if (on_primary) {
        look.look.fill = .accent_active;
        look.look.text = .accent_ink;
        look.look.border = .accent;
        if (pixel) {
            const sem = themes.tokens_of(&ctx.options.theme);
            look.fill_override = sem.btn_primary_kbd_bg;
            border_override = sem.btn_primary_kbd_border;
            ink_override = sem.btn_primary_kbd_fg;
        }
    }
    try element.styled_open(ctx, id, look, .{
        .tag = meta.tag,
        .semantic = .text,
        .accessible_label = meta.label,
        .height = badge.chip_height(ctx),
        .padding_x = if (pixel) .sm else .xs,
        .align_y = .center,
        .overlay_border = pixel or !picked,
        .border_override = border_override,
    });
    _ = try element.label(ctx, @src(), meta.label, .{
        .role = .mono,
        .color = look.text(),
        .ink_override = ink_override,
        .wrap = .none,
        // The ink of the name takes the middle of the cap, not its line box.
        .ink_anchor = .{ .box = id },
    });
    ctx.close();
}
