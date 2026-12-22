//! IconButton: a square button with one icon, an optional tooltip and a loading spinner.
//! `IconButton.new(name, icon)` takes the icon button sizes (Compact 18 / Default 20 / Medium 24 /
//! Large 28); `fixed(name, icon, side)` an exact side (a toolbar control); `row(name, icon,
//! side)` the action of a list row: no fill at rest, the hover fill under the pointer, a faint
//! icon that turns to text on hover and to the success color while selected; `action(name,
//! icon, side)` a round action shown on a row under the pointer: a muted icon at rest, a strong
//! icon on the hover fill. `button` and `draw` are the same button for a begin/end screen.

const std = @import("std");
const command = @import("ymui").command;
const component = @import("ymui").component;
const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const progress = @import("../content/progress.zig");
const Spinner = @import("../content/spinner.zig");
const tooltip_file = @import("../overlays/tooltip.zig");
const Button = @import("kit_button.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const Window = elements.Window;

/// Default logical pixel side of a square icon button at UI scale 1 (`metrics.line == 20`),
/// matching the diff toolbar stacked/split segment.
pub const DEFAULT_SIDE: f32 = 20;

/// The side of a control-shaped icon button for `size` in the frame's unit.
/// Follows `metrics.line` (the UI scale) in pixels and stays one line in cells.
pub fn side_of(frame_metrics: *const metrics.Metrics, size: metrics.ControlSize) f32 {
    const pixels_at_line_20: f32 = switch (size) {
        .compact => 18,
        .default => DEFAULT_SIDE,
        .medium => 24,
        .large => 28,
    };
    return switch (frame_metrics.unit) {
        .cell => frame_metrics.line,
        .pixel => pixels_at_line_20 * frame_metrics.line / 20,
    };
}

/// The box of the button.
pub const Shape = enum(u8) {
    /// As high as the control `size`, in the look of `variant`, the hover eased.
    control,
    /// `side` wide in the icon look; one line high in cells, the icon at its start.
    fixed,
    /// `fixed` as the action of a list row: the selection shows in the icon's color.
    row,
    /// `side` wide and high, round: a muted icon at rest, a strong icon on the hover fill. No
    /// tab stop; the tooltip shows above.
    action,
    /// `action` with a tab stop and the fills of the primary and danger variants.
    round,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// Accessible name for assistive technology; overrides `accessible_label` and tooltip fallback.
    accessible_name: []const u8 = "",
    /// Empty: falls back to `tooltip_text`, then the icon tag name.
    accessible_label: []const u8 = "",
    shape: Shape = .control,
    variant: Button.Variant = .icon,
    size: metrics.ControlSize = .default,
    /// The side of the fixed and row shapes, in the frame's unit.
    side: f32 = 0,
    semantic: command.Semantic = .button,
    align_x: element.Align = .center,
    /// Null: the radius of the style.
    radius: ?metrics.Radius = null,
    /// Shown after a hover delay; empty: no tooltip.
    tooltip_text: []const u8 = "",
    tooltip_options: tooltip_file.Options = .{},
    /// False: Tab does not stop on it.
    tab: bool = true,
    tab_index: u16 = 0,
    /// The chosen look; a row action shows it in the icon's color.
    on: bool = false,
    disabled: bool = false,
    /// A spinner replaces the icon; it takes no input.
    loading: bool = false,
    /// The icon turns.
    spin: bool = false,
    /// True: hidden at rest; hovering reveals the icon (and hover fill when enabled).
    hover_reveal: bool = false,
    /// Null: by the size, or small for a row action and a close icon.
    icon_size: ?command.IconSize = null,
    rotation: f32 = 0,
    /// Optional hit from a caller that manages focus; the button does not read events or use
    /// `key` in this case. `button` needs its ID registered in this scope by `ctx.make_id`;
    /// `draw` takes it from any scope.
    interaction: ?element.Interaction = null,
};

const FixedSlot = struct {
    size: f32,
    shape: Shape,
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

/// Square icon button with an exact side in the frame's unit (e.g. a compact toolbar control).
pub fn fixed(name: []const u8, icon: command.Icon, side: f32) Element {
    return fixed_slot(name, icon, .{ .size = side, .shape = .fixed });
}

/// The square action of a list row, `side` wide.
pub fn row(name: []const u8, icon: command.Icon, side: f32) Element {
    return fixed_slot(name, icon, .{ .size = side, .shape = .row });
}

/// The round action of a row under the pointer, `side` wide.
pub fn action(name: []const u8, icon: command.Icon, side: f32) Element {
    return fixed_slot(name, icon, .{ .size = side, .shape = .action });
}
/// The round control of a toolbar, `side` wide: `action` with a tab stop. `primary` is the main
/// action on the text color; `danger` while selected is a live state in a danger frame.
pub fn round(name: []const u8, icon: command.Icon, side: f32) Element {
    return fixed_slot(name, icon, .{ .size = side, .shape = .round });
}

fn fixed_slot(name: []const u8, icon: command.Icon, slot: FixedSlot) Element {
    assert(slot.size > 0);
    assert(slot.shape != .control);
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
    const hit = try draw(ctx, id, meta.icon, options_of(meta));
    try components.queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}

fn lower_fixed(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(FixedSlot, window.widget_of(node).data).*;
    var options = options_of(meta);
    options.shape = slot.shape;
    options.side = slot.size;
    const hit = try draw(ctx, id, meta.icon, options);
    try components.queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}

fn options_of(meta: elements.NodeMeta) Options {
    return .{
        .tag = meta.tag,
        .accessible_label = meta.label,
        .variant = .of(meta.style),
        .size = meta.control_size,
        .tooltip_text = meta.tooltip_text,
        .tooltip_options = meta.tooltip_options,
        .tab = !meta.no_tab_stop,
        .tab_index = meta.tab_index,
        .on = meta.selected,
        .disabled = meta.disabled,
        .loading = meta.loading,
        .spin = meta.spin,
        .icon_size = meta.icon_size,
        .rotation = meta.rotation,
    };
}

/// `draw` under the id that `src` and `options.key` give; true when it fired.
pub fn button(
    ctx: *Context,
    src: SourceLocation,
    icon: command.Icon,
    options: Options,
) Error!bool {
    var id: Id = undefined;
    if (options.interaction) |hit| {
        const decl = ctx.ids.get(hit.id) orelse unreachable;
        assert(decl.parent == (ctx.scope.getLastOrNull() orelse .none));
        id = hit.id;
    } else {
        id = try ctx.make_id(src, options.key);
    }
    return (try draw(ctx, id, icon, options)).fired();
}

/// Resolves the accessible name of an icon button across all shapes.
pub fn resolved_accessible_name(icon: command.Icon, options: Options) []const u8 {
    if (options.accessible_name.len > 0) return options.accessible_name;
    if (options.accessible_label.len > 0) return options.accessible_label;
    if (options.tooltip_text.len > 0) return options.tooltip_text;
    return @tagName(icon);
}
/// The variant of a round button over its quiet look; the focus ring stays.
fn round_look(resolved: *element.Resolved, options: Options, inert: bool, pixel: bool) void {
    assert(options.shape == .round);
    switch (options.variant) {
        .primary => {
            resolved.look.fill = if (!inert) .text else if (pixel) .off else .border;
            resolved.look.text = .surface;
        },
        .danger => {
            if (!resolved.states.hover) resolved.look.text = .danger;
            if (!options.on or !pixel) return;
            if (!resolved.states.hover) resolved.look.fill = .raised;
            if (resolved.states.focus) return;
            resolved.border = .thin;
            resolved.look.border = .danger;
        },
        .icon, .secondary, .subtle, .link => {},
    }
}

/// The button under `id`, and its input: Enter or Space fires it while it holds the focus.
pub fn draw(
    ctx: *Context,
    id: Id,
    icon: command.Icon,
    options: Options,
) Error!element.Interaction {
    assert(icon != .none);
    if (options.shape != .control) assert(options.side > 0);
    const inert = options.disabled or options.loading;
    const interact: element.InteractOptions = .{
        .tab = if (options.tab and options.shape != .action) .stop else null,
        .disabled = inert,
        .tab_index = options.tab_index,
    };
    // A supplied hit may come from a scope outside the button (a row reads it first).
    var hit: element.Interaction = undefined;
    if (options.interaction) |supplied| {
        assert(supplied.id == id);
        hit = if (inert) .{ .id = id } else supplied;
    } else {
        hit = try element.interact(ctx, @src(), id, interact);
    }
    const row_shape = options.shape == .row;
    const pixel = ctx.metrics.unit == .pixel;
    var resolved: element.Resolved = undefined;
    var box: element.BoxOptions = .{
        .tag = options.tag,
        .semantic = options.semantic,
        .semantic_state = .{ .on = options.on, .disabled = inert },
        .accessible_label = resolved_accessible_name(icon, options),
        .align_x = .center,
        .align_y = .center,
    };
    switch (options.shape) {
        .control => {
            // A loading danger button keeps its normal tint. It is still disabled for input.
            const disabled_look = options.disabled or
                (options.loading and options.variant != .danger);
            const states = hit.states(options.on, disabled_look);
            const style_id = options.variant.style();
            resolved = try element.resolve_hover(ctx, @src(), id, style_id, states);
            const side = side_of(&ctx.metrics, options.size);
            box.width = if (pixel) .{ .fixed = side } else .fit;
            box.height = if (pixel) .{ .fixed = side } else .fit;
            box.padding = if (pixel) .none else .xs;
            box.overlay_border = true;
            box.align_x = options.align_x;
        },
        .action, .round => {
            const states = hit.states(false, inert);
            resolved = element.resolve(ctx, .icon, .none, states);
            resolved.radius = if (options.shape == .round) .pill else .round;
            resolved.look.fill = if (hit.hovered) .hover else .none;
            resolved.look.fill_opacity = 255;
            resolved.fill_override = null;
            resolved.look.text = if (hit.hovered) .strong else .muted;
            if (options.shape == .round) {
                box.overlay_border = true;
                round_look(&resolved, options, inert, pixel);
            }
            box.width = .{ .fixed = options.side };
            box.height = .{ .fixed = options.side };
        },
        .fixed, .row => {
            // A row action shows its selection in the icon's color, not in a fill.
            const states = hit.states(options.on and !row_shape, inert);
            resolved = element.resolve(ctx, .icon, .none, states);
            if (row_shape) {
                resolved.radius = .chip;
                resolved.look.fill = if (hit.hovered) .hover else .none;
                resolved.look.text = if (options.on)
                    .success
                else if (hit.hovered) .text else if (inert) .faint else .faint_text;
            }
            box.width = .{ .fixed = options.side };
            // A cell button is one line high, its icon at the start on a whole cell.
            const line = ctx.metrics.line;
            box.height = .{ .fixed = if (pixel) options.side else @min(options.side, line) };
            box.align_x = if (pixel) .center else .start;
        },
    }
    if (options.radius) |radius| resolved.radius = radius;
    const revealed = !options.hover_reveal or hit.hovered or blk: {
        if (ctx.target_of(id)) |target| break :blk ctx.hovered(target);
        ctx.note_unprobed_mount(id);
        break :blk false;
    };
    if (!revealed) {
        resolved.look.fill = .none;
        resolved.fill_override = null;
    }
    try element.styled_open(ctx, id, resolved, box);
    var tip = options.tooltip_options;
    if (options.shape == .action) tip.side = .above;
    try tooltip_file.Tooltip.new(id).text(options.tooltip_text).with(tip).show(ctx);
    if (revealed) {
        const control = options.shape == .control;
        const spinning = options.loading or options.spin;
        const draw_icon = if (options.loading) command.Icon.loader_circle else icon;
        const face: ?Spinner.Face = if (spinning)
            Spinner.face(ctx, @src(), Spinner.PERIOD_MS)
        else
            null;
        const icon_size: command.IconSize = options.icon_size orelse if (control)
            progress.icon_size_of(options.size)
        else if (row_shape or draw_icon == .close)
            .small
        else if (options.shape == .round) .normal else .medium;
        _ = try element.label(ctx, @src(), if (face) |f| f.glyph else draw_icon.glyph(), .{
            .semantic = .none,
            .color = resolved.text(),
            .opacity = if (control) resolved.look.text_opacity else 255,
            .mods = if (control) resolved.focus_mark(&ctx.metrics) else .{},
            .icon = draw_icon,
            .icon_size = icon_size,
            .rotation = if (face) |f| f.rotation else options.rotation,
            .wrap = .none,
        });
    }
    ctx.close();
    if (inert) assert(!hit.fired());
    return hit;
}
