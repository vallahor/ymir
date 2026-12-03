//! A square icon button with an optional tooltip and a loading spinner.
//! `IconButton.new(name, icon)` takes the control sizes (Compact 18 / Default 22 / Medium 28 /
//! Large 32); `plain(name, icon)` the frameless button of `component.icon_button`;
//! `fixed(name, icon, side)` an exact side (a toolbar control); `row(name, icon,
//! side)` the action of a list row: no fill at rest, the hover fill under the pointer, a faint
//! icon that turns to text on hover and to the success color while selected.

const std = @import("std");
const buttons = @import("../buttons.zig");
const command = @import("../command.zig");
const component = @import("../component.zig");
const components = @import("../components.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const progress = @import("../progress.zig");
const tooltip_file = @import("../tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Window = elements.Window;

const FixedSlot = struct {
    size: f32,
    row: bool,
};

pub fn new(name: []const u8, icon: command.Icon) Element {
    return elements.widget(.{ .lower = lower, .data = 0 })
        .id(name)
        .icon(icon)
        .style(.icon)
        .size(.default)
        .focusable()
        .semantic(.button);
}

/// The frameless icon button of `component.icon_button`: the icon style, the medium side.
pub fn plain(name: []const u8, icon: command.Icon) Element {
    return elements.widget(.{ .lower = lower_plain, .data = 0 })
        .id(name)
        .icon(icon)
        .focusable()
        .semantic(.button);
}

/// Square icon button with an exact side in the frame's unit (e.g. a compact toolbar control).
pub fn fixed(name: []const u8, icon: command.Icon, side: f32) Element {
    return fixed_slot(name, icon, .{ .size = side, .row = false });
}

/// The square action of a list row, `side` wide.
pub fn row(name: []const u8, icon: command.Icon, side: f32) Element {
    return fixed_slot(name, icon, .{ .size = side, .row = true });
}

fn fixed_slot(name: []const u8, icon: command.Icon, slot: FixedSlot) Element {
    assert(slot.size > 0);
    const window = elements.active_window();
    const index = window.alloc_slot(FixedSlot, slot) orelse return .none;
    return elements.widget(.{ .lower = lower_fixed, .data = index })
        .id(name)
        .icon(icon)
        .style(.icon)
        .semantic(.button);
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    assert(meta.icon != .none);
    const inert = meta.disabled or meta.loading;
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = inert,
        .tab_index = meta.tab_index,
    });
    const variant = components.variant_of(meta.style);
    if (!meta.loading and !meta.spin and meta.icon_size == null) {
        const fired = try buttons.icon_only(ctx, @src(), meta.icon, .{
            .tag = meta.tag,
            .variant = variant,
            .size = meta.control_size,
            .accessible_label = if (meta.label.len > 0) meta.label else null,
            .tooltip_text = "",
            .on = meta.selected,
            .disabled = meta.disabled,
            .tab_index = meta.tab_index,
            .interaction = hit,
        });
        if (meta.tooltip_text.len > 0) {
            try tooltip_file.Tooltip.new(id)
                .text(meta.tooltip_text)
                .with(meta.tooltip_options)
                .show(ctx);
        }
        try components.queue_hit_events(ctx, window, meta, id, hit, fired);
        return;
    }
    const disabled_look = meta.disabled or (meta.loading and variant != .danger);
    const states = hit.states(meta.selected, disabled_look);
    const resolved = try element.resolve_hover(ctx, @src(), id, variant.style(), states);
    const height = ctx.metrics.control_height(meta.control_size);
    const pixel = ctx.metrics.unit == .pixel;
    try element.styled_open(ctx, id, resolved, .{
        .tag = meta.tag,
        .semantic = .button,
        .accessible_label = if (meta.label.len > 0) meta.label else @tagName(meta.icon),
        .width = if (pixel) .{ .fixed = height } else .fit,
        .height = if (pixel) .{ .fixed = height } else .fit,
        .padding = if (pixel) .none else .xs,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.Tooltip.new(id)
            .text(meta.tooltip_text)
            .with(meta.tooltip_options)
            .show(ctx);
    }
    const icon_size = meta.icon_size orelse progress.icon_size_of(meta.control_size);
    const spinning = meta.loading or meta.spin;
    const face: ?progress.SpinFace = if (spinning) progress.spin_face(ctx, @src()) else null;
    const draw_icon = if (meta.loading) command.Icon.loader_circle else meta.icon;
    _ = try element.label(ctx, @src(), if (face) |f| f.glyph else draw_icon.glyph(), .{
        .color = resolved.text(),
        .opacity = resolved.look.text_opacity,
        .mods = resolved.focus_mark(&ctx.metrics),
        .icon = draw_icon,
        .icon_size = icon_size,
        .rotation = if (face) |f| f.rotation else meta.rotation,
        .wrap = .none,
    });
    ctx.close();
    try components.queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}

fn lower_plain(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    const fired = try component.icon_button_at(ctx, @src(), id, hit, meta.icon, .{
        .accessible_label = if (meta.label.len > 0) meta.label else null,
        .tag = meta.tag,
        .on = meta.selected,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.Tooltip.new(id)
            .text(meta.tooltip_text)
            .with(meta.tooltip_options)
            .show(ctx);
    }
    try components.queue_hit_events(ctx, window, meta, id, hit, fired);
}

fn lower_fixed(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(FixedSlot, window.widget_of(node).data).*;
    const hit = try draw(ctx, id, meta.icon, slot.size, .{
        .tag = meta.tag,
        .accessible_label = meta.label,
        .tab = !meta.no_tab_stop,
        .tab_index = meta.tab_index,
        .selected = meta.selected,
        .disabled = meta.disabled,
        .loading = meta.loading,
        .spin = meta.spin,
        .row = slot.row,
        .icon_size = meta.icon_size,
        .rotation = meta.rotation,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.Tooltip.new(id)
            .text(meta.tooltip_text)
            .with(meta.tooltip_options)
            .show(ctx);
    }
    try components.queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}

/// The look and state of `draw`: the methods of `fixed` and `row`.
pub const Options = struct {
    tag: []const u8 = "",
    accessible_label: []const u8 = "",
    tab: bool = false,
    tab_index: ?u16 = null,
    selected: bool = false,
    disabled: bool = false,
    loading: bool = false,
    spin: bool = false,
    row: bool = false,
    icon_size: ?command.IconSize = null,
    rotation: f32 = 0,
};

/// `fixed` (or `row`) for a begin/end screen: the button `side` wide under `id`, and its input.
pub fn draw(
    ctx: *Context,
    id: Id,
    icon: command.Icon,
    side: f32,
    options: Options,
) Error!element.Interaction {
    assert(icon != .none);
    assert(side > 0);
    const inert = options.disabled or options.loading;
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (options.tab) .stop else null,
        .disabled = inert,
        .tab_index = options.tab_index orelse 0,
    });
    // A row action shows its selection in the icon's color, not in a fill.
    const states = hit.states(options.selected and !options.row, inert);
    var resolved = element.resolve(ctx, .icon, .none, states);
    if (options.row) {
        resolved.radius = .chip;
        resolved.look.fill = if (hit.hovered) .hover else .none;
        resolved.look.text = if (options.selected)
            .success
        else if (hit.hovered) .text else .faint;
    }
    const pixel = ctx.metrics.unit == .pixel;
    try element.styled_open(ctx, id, resolved, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = options.accessible_label,
        .width = .{ .fixed = side },
        // A cell button is one line high.
        .height = .{ .fixed = if (pixel) side else @min(side, ctx.metrics.line) },
        // In a terminal the icon sits at the start, on a whole cell.
        .align_x = if (pixel) .center else .start,
        .align_y = .center,
    });
    const spinning = options.loading or options.spin;
    const face: ?progress.SpinFace = if (spinning) progress.spin_face(ctx, @src()) else null;
    const draw_icon = if (options.loading) command.Icon.loader_circle else icon;
    const icon_size: command.IconSize = options.icon_size orelse
        if (options.row or draw_icon == .close) .small else .medium;
    _ = try element.label(ctx, @src(), if (face) |f| f.glyph else draw_icon.glyph(), .{
        .color = resolved.text(),
        .icon_size = icon_size,
        .icon = draw_icon,
        .rotation = if (face) |f| f.rotation else options.rotation,
        .wrap = .none,
    });
    ctx.close();
    return hit;
}
