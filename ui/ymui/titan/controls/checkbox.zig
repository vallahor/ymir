//! A checkbox: a 16 px box (or "[x]" in cells) and its label, one pointer and keyboard target.
//! A click on the box or the label, Enter or Space toggles the value. A mixed box shows a minus
//! bar ("[-]"); a toggle from mixed checks it, and the caller clears `mixed`.
//!
//! `Checkbox.new(key).label("Remember").checked(&value).show(ctx, @src())` draws it and is true
//! when the value toggled. `.element()` puts the same checkbox in an element tree; its
//! `on_change` listener runs on a toggle.

const Checkbox = @This();
const std = @import("std");
const command = @import("ymui").command;
const id_file = @import("ymui").id;
const context = @import("ymui").context;
const element_file = @import("ymui").element;
const elements = @import("ymui").elements;
const metrics = @import("ymui").metrics;
const themes = @import("ymui").themes;

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

key: Key = .none,
text: []const u8 = "",
/// The value; `show` needs it. It lives for the frame that draws the checkbox.
value: ?*bool = null,
look: Look = .{},

const Look = struct {
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    /// Some of the values under it are on: the box shows a minus bar.
    mixed: bool = false,
    /// The value is not valid: the box shows the error border.
    invalid: bool = false,
};

/// The side of the box in pixels at scale 1, and of the minus bar.
const BOX_PIXELS: f32 = 16;
const BAR_WIDTH_PIXELS: f32 = 8;
const BAR_HEIGHT_PIXELS: f32 = 2;

pub fn new(key: Key) Checkbox {
    return .{ .key = key };
}

/// The text on the right of the box; it also names the box.
pub fn label(checkbox: Checkbox, text: []const u8) Checkbox {
    var next = checkbox;
    next.text = text;
    return next;
}

pub fn checked(checkbox: Checkbox, value: *bool) Checkbox {
    var next = checkbox;
    next.value = value;
    return next;
}

pub fn tag(checkbox: Checkbox, name: []const u8) Checkbox {
    var next = checkbox;
    next.look.tag = name;
    return next;
}

pub fn disabled(checkbox: Checkbox, value: bool) Checkbox {
    var next = checkbox;
    next.look.disabled = value;
    return next;
}

pub fn tab_index(checkbox: Checkbox, value: u16) Checkbox {
    var next = checkbox;
    next.look.tab_index = value;
    return next;
}

pub fn mixed(checkbox: Checkbox, value: bool) Checkbox {
    var next = checkbox;
    next.look.mixed = value;
    return next;
}

pub fn invalid(checkbox: Checkbox, value: bool) Checkbox {
    var next = checkbox;
    next.look.invalid = value;
    return next;
}

/// The text of the box in a terminal.
pub fn cell_text(on: bool, is_mixed: bool) []const u8 {
    if (is_mixed) return "[-]";
    return if (on) "[x]" else "[ ]";
}

/// Draws the checkbox. True when the value toggled.
pub fn show(checkbox: Checkbox, ctx: *Context, src: SourceLocation) Error!bool {
    const value = checkbox.value orelse unreachable; // `checked` sets the value.
    const look = checkbox.look;
    const id = try ctx.make_id(src, checkbox.key);
    const hit = try element_file.interact(ctx, src, id, .{
        .disabled = look.disabled,
        .tab_index = look.tab_index,
    });
    const toggled = hit.fired();
    if (toggled) value.* = if (look.mixed) true else !value.*;
    assert(!(toggled and look.disabled));
    const shown_mixed = look.mixed and !toggled;
    var states = hit.states(value.* or shown_mixed, look.disabled);
    states.invalid = look.invalid;
    var resolved = element_file.resolve(ctx, .check, .none, states);
    const pixel = ctx.metrics.unit == .pixel;
    var box_border_override: ?command.Rgba = null;
    var check_ink_override: ?command.Rgba = null;
    if (pixel and !look.disabled) {
        const sem = themes.tokens_of(&ctx.options.theme);
        if (value.* or shown_mixed) {
            resolved.fill_override = if (states.hover)
                sem.btn_primary_hover_bg
            else
                sem.btn_primary_bg;
            if (!states.focus and !look.invalid) {
                box_border_override = if (states.hover)
                    sem.btn_primary_hover_border
                else
                    sem.btn_primary_border;
            }
            check_ink_override = if (states.hover) sem.btn_primary_hover_fg else sem.btn_primary_fg;
        } else {
            resolved.fill_override = if (states.hover) sem.hover else sem.input;
            if (!states.focus and !look.invalid) {
                box_border_override = if (states.hover) sem.border_focus else sem.border;
            }
        }
    }
    try element_file.box_open(ctx, id, .{
        .tag = look.tag,
        .semantic = .checkbox,
        .accessible_label = checkbox.text,
        .states = states,
        .align_y = .center,
        .gap = .sm,
    });
    // A cell has no room for a ring: the label is underlined after Tab.
    const ring_mark: metrics.Modifiers = .{ .underline = !pixel and hit.ring };
    if (pixel) {
        const scale = ctx.metrics.line / 20;
        const side: element_file.Sizing = .{ .fixed = BOX_PIXELS * scale };
        const box_id = try ctx.make_id(src, .{ .text = "box" });
        try element_file.styled_open(ctx, box_id, resolved, .{
            .width = side,
            .height = side,
            .align_x = .center,
            .align_y = .center,
            .overlay_border = true,
            .border_override = box_border_override,
        });
        if (shown_mixed) {
            _ = try element_file.box_begin(ctx, @src(), .{
                .width = .{ .fixed = BAR_WIDTH_PIXELS * scale },
                .height = .{ .fixed = @max(1, BAR_HEIGHT_PIXELS * scale) },
                .fill = resolved.text(),
                .fill_override = check_ink_override,
            });
            ctx.close();
        } else if (value.*) {
            _ = try element_file.label(ctx, @src(), command.Icon.check.glyph(), .{
                .icon = .check,
                .icon_size = .small,
                .color = resolved.text(),
                .ink_override = check_ink_override,
                .wrap = .none,
            });
        }
        ctx.close();
    } else {
        _ = try element_file.label(ctx, @src(), cell_text(value.*, shown_mixed), .{
            // The style's invalid border color marks the brackets: a cell has no border.
            .color = if (look.invalid and !look.disabled) resolved.look.border else resolved.text(),
            .wrap = .none,
        });
    }
    _ = try element_file.label(ctx, src, checkbox.text, .{
        .color = if (look.disabled) .faint else .text,
        .mods = ring_mark,
        .wrap = .none,
    });
    ctx.close();
    return toggled;
}

/// The frame slot of an element checkbox: the value is a window ref, not a stored pointer.
const Slot = struct {
    value_ref: elements.ViewIndex,
    text: []const u8,
    look: Look,
};

/// The checkbox as an element of a tree. The element's tag, tab index and disabled flag apply.
pub fn element(checkbox: Checkbox) elements.Element {
    const value = checkbox.value orelse unreachable; // `checked` sets the value.
    const window = elements.active_window();
    const ref = window.add_ref(value) orelse return .none;
    const index = window.alloc_slot(Slot, .{
        .value_ref = ref,
        .text = checkbox.text,
        .look = checkbox.look,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(Slot, window.widget_of(node).data).*;
    var checkbox: Checkbox = .{
        .key = .{ .number = @backingInt(id) },
        .text = slot.text,
        .value = window.ref_of(bool, slot.value_ref),
        .look = slot.look,
    };
    if (meta.tag.len > 0) checkbox.look.tag = meta.tag;
    if (meta.tab_index != 0) checkbox.look.tab_index = meta.tab_index;
    checkbox.look.disabled = checkbox.look.disabled or meta.disabled;
    if (try checkbox.show(ctx, @src()) and meta.change != .none) {
        try window.queue(meta.change, .{ .changed = true });
    }
}
