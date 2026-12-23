//! The elements that screens call: `box_begin` / `box_end`, `label` and `button`, and the
//! interaction that every component shares (`interact`). Each takes `@src()` first and tokens
//! only (spacing, border kind, radius, color token, text role, style); the frame's Metrics turns
//! the tokens into numbers.

const std = @import("std");
const layout_types = @import("layout_types.zig");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const style_file = @import("style.zig");
const focus_file = @import("focus.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const ColorToken = command.ColorToken;
const Rect = metrics.Rect;
const Metrics = metrics.Metrics;
const Style = style_file.Style;
const StyleId = style_file.StyleId;
const States = style_file.States;
const SourceLocation = std.lang.SourceLocation;

pub const Direction = enum(u8) { row, column };
pub const Align = enum(u8) { start, center, end };

pub const Sizing = union(enum) {
    /// The size of the content.
    fit,
    /// The space that is left, shared with the other `grow` siblings.
    grow,
    /// A part (0 to 1) of the parent.
    percent: f32,
    /// A size in the frame's unit. Only components use it, with a number from the Metrics
    /// (a border width, the frame size); screens use the tokens.
    fixed: f32,
};

/// The sides of a box that have its border.
pub const Sides = bitpack struct(u8) {
    left: bool = true,
    right: bool = true,
    top: bool = true,
    bottom: bool = true,
    _padding: u4 = 0,

    pub const all: Sides = .{};
};

/// Optional per-edge padding. The other edges keep the box's symmetric padding.
pub const Insets = struct {
    left: ?metrics.Space = null,
    right: ?metrics.Space = null,
    top: ?metrics.Space = null,
    bottom: ?metrics.Space = null,
};

pub const BoxOptions = struct {
    key: Key = .none,
    /// The test tag (G9): tests find the element by it.
    tag: []const u8 = "",
    /// What the box is to a screen reader; the components set it.
    semantic: command.Semantic = .none,
    /// Explicit stored semantic accessibility state flags. Merged with `states` and focus.
    semantic_state: command.SemanticState = .{},
    accessible_label: []const u8 = "",
    /// Stored accessible value (for example, a text field's text or slider reading).
    accessible_value: []const u8 = "",
    states: States = .{},
    direction: Direction = .row,
    width: Sizing = .fit,
    height: Sizing = .fit,
    /// Bounds of a `fit` or `grow` size in the frame's unit; a max of 0 has no bound. A
    /// centered page column is `grow` with a max.
    width_min: f32 = 0,
    width_max: f32 = 0,
    height_min: f32 = 0,
    height_max: f32 = 0,
    padding: metrics.Space = .none,
    /// Each edge overrides its axis, and each axis overrides uniform padding.
    padding_x: ?metrics.Space = null,
    padding_y: ?metrics.Space = null,
    padding_left: ?metrics.Space = null,
    padding_right: ?metrics.Space = null,
    padding_top: ?metrics.Space = null,
    padding_bottom: ?metrics.Space = null,
    /// A decorative pixel border leaves the content rect unchanged. Cell borders need room.
    overlay_border: bool = false,
    /// Resting border added to horizontal pixel padding so framed controls keep the same clear
    /// side inset inside their stroke as frameless siblings.
    pad_border_x: metrics.BorderKind = .none,
    /// Draw a shadow from this surface, not from its enclosing layout box.
    popup_shadow: bool = false,
    insets: Insets = .{},
    gap: metrics.Space = .none,
    fill: ColorToken = .none,
    border: metrics.BorderKind = .none,
    border_color: ColorToken = .border,
    /// Override the painted color without changing the semantic border role.
    border_override: ?command.Rgba = null,
    border_sides: Sides = .all,
    /// Dash the border; a dashed border is never paired with the fill.
    border_dash: ?command.Dash = null,
    /// False for a separator painted over an otherwise centered pixel row.
    reserve_border: bool = true,
    radius: metrics.Radius = .none,
    square_bottom: bool = false,
    /// Paint this color in place of `fill`; `fill` keeps the semantic role.
    fill_override: ?command.Rgba = null,
    snap_fill_origin: bool = false,
    join: command.BottomJoin = .none,
    composer_hill: ?command.ComposerHill = null,
    align_x: Align = .start,
    align_y: Align = .start,
    clip_x: bool = false,
    clip_y: bool = false,
};

pub const Wrap = enum(u8) { words, newlines, none };

pub const LabelOptions = struct {
    accessible_label: []const u8 = "",
    /// Optional explicit semantic role; null uses `.link` when `link` is non-empty else `.text`.
    semantic: ?command.Semantic = null,
    key: Key = .none,
    tag: []const u8 = "",
    role: metrics.TextRole = .ui,
    type_style: metrics.TypeStyle = .normal,
    color: ColorToken = .text,
    ink_override: ?command.Rgba = null,
    /// The code role of the text: the theme's code color replaces `color`'s.
    code: command.CodeRole = .none,
    mods: metrics.Modifiers = .{},
    wrap: Wrap = .words,
    /// Where each line of a wrapped text sits in the text box.
    text_align: Align = .start,
    text_width: command.TextWidth = .label,
    ink_anchor: command.InkAnchor = .none,
    opacity: u8 = 255,
    shine: ?command.Sweep = null,
    icon: command.Icon = .none,
    icon_size: command.IconSize = .normal,
    /// A clockwise turn of the icon about its center, in radians. A terminal ignores it.
    rotation: f32 = 0,
    file_icon: ?command.FileIcon = null,
    /// The target of a link text; empty: not a link. A terminal gets it as OSC 8.
    link: []const u8 = "",
    /// Bands painted under the text. They never divide it: the glyphs and the box are the same
    /// with and without marks.
    marks: []const command.TextMark = &.{},
};

pub fn sizing_axis(sizing: Sizing) layout_types.SizingAxis {
    return switch (sizing) {
        .fit => .{ .type = .fit },
        .grow => .{ .type = .grow },
        .percent => |part| .{ .size = .{ .percent = part }, .type = .percent },
        .fixed => |size| .{ .size = .{ .min_max = .{ .min = size, .max = size } }, .type = .fixed },
    };
}

/// `sizing_axis` with the bounds of a `fit` or `grow` size; other sizes keep their own.
pub fn sizing_axis_bounded(sizing: Sizing, min: f32, max: f32) layout_types.SizingAxis {
    std.debug.assert(min >= 0);
    std.debug.assert(max == 0 or max >= min);
    var axis = sizing_axis(sizing);
    switch (sizing) {
        .fit, .grow => {
            // A max of 0 keeps the axis's own max (no bound), not a size of 0.
            axis.size.min_max.min = min;
            if (max > 0) axis.size.min_max.max = max;
        },
        .percent, .fixed => {},
    }
    return axis;
}

/// The padding of a box. A bordered box keeps at least the border's width inside on each
/// side: the layout draws a border over the box, and in cells it would cover the content.
pub fn box_padding(frame_metrics: *const Metrics, padding: metrics.Space, border: metrics.BorderKind) u16 {
    return @max(frame_metrics.space(padding), frame_metrics.border(border));
}

/// The layout declaration of a box in the frame's unit.
pub fn box_declaration(ctx: *const Context, options: BoxOptions) layout_types.ElementDeclaration {
    const frame_metrics = &ctx.metrics;
    const horizontal = options.padding_x orelse options.padding;
    const vertical = options.padding_y orelse options.padding;
    const border: metrics.BorderKind = if (!options.reserve_border or
        (options.overlay_border and frame_metrics.unit == .pixel))
        .none
    else
        options.border;
    const border_width = frame_metrics.border(options.border);
    const extra_x: u16 = if (frame_metrics.unit == .pixel)
        frame_metrics.border(options.pad_border_x)
    else
        0;
    const sides = options.border_sides;
    var radius = frame_metrics.radius(options.radius);
    // On a small button the two pill corners meet at the center of its short side.
    if (options.radius == .pill and frame_metrics.unit == .pixel) {
        if (options.width == .fixed) radius = @min(radius, options.width.fixed / 2);
        if (options.height == .fixed) radius = @min(radius, options.height.fixed / 2);
    }
    return .{
        .layout = .{
            .sizing = .{
                .width = sizing_axis_bounded(options.width, options.width_min, options.width_max),
                .height = sizing_axis_bounded(
                    options.height,
                    options.height_min,
                    options.height_max,
                ),
            },
            .padding = .{
                .left = box_padding(
                    frame_metrics,
                    options.insets.left orelse options.padding_left orelse horizontal,
                    if (sides.left) border else .none,
                ) + if (sides.left) extra_x else 0,
                .right = box_padding(
                    frame_metrics,
                    options.insets.right orelse options.padding_right orelse horizontal,
                    if (sides.right) border else .none,
                ) + if (sides.right) extra_x else 0,
                .top = box_padding(
                    frame_metrics,
                    options.insets.top orelse options.padding_top orelse vertical,
                    if (sides.top) border else .none,
                ),
                .bottom = box_padding(
                    frame_metrics,
                    options.insets.bottom orelse options.padding_bottom orelse vertical,
                    if (sides.bottom) border else .none,
                ),
            },
            .child_gap = frame_metrics.space(options.gap),
            .child_alignment = .{
                .x = switch (options.align_x) {
                    .start => .left,
                    .center => .center,
                    .end => .right,
                },
                .y = switch (options.align_y) {
                    .start => .top,
                    .center => .center,
                    .end => .bottom,
                },
            },
            .layout_direction = switch (options.direction) {
                .row => .left_to_right,
                .column => .top_to_bottom,
            },
        },
        .background_color = if (options.fill == .none) .{} else ctx.rgba_of(options.fill),
        .corner_radius = .{
            .top_left = radius,
            .top_right = radius,
            .bottom_left = if (options.square_bottom) 0 else radius,
            .bottom_right = if (options.square_bottom) 0 else radius,
        },
        .clip = .{ .horizontal = options.clip_x, .vertical = options.clip_y },
        .border = .{
            .color = if (options.border == .none) .{} else ctx.rgba_of(options.border_color),
            .width = .{
                .left = if (sides.left) border_width else 0,
                .right = if (sides.right) border_width else 0,
                .top = if (sides.top) border_width else 0,
                .bottom = if (sides.bottom) border_width else 0,
            },
        },
    };
}

/// Opens a box with an id that the caller made.
pub fn box_open(ctx: *Context, id: Id, options: BoxOptions) Error!void {
    try box_open_fill(ctx, id, options, null);
}

/// The exact lengths of a box that the space tokens do not hold, in the frame's unit.
pub const Exact = struct {
    left: ?u16 = null,
    right: ?u16 = null,
    top: ?u16 = null,
    bottom: ?u16 = null,
    gap: ?u16 = null,
    offset_y: f32 = 0,
};

/// Derives stored semantic state from explicit overrides, visual states, and current focus.
pub fn semantic_state_of(
    ctx: *const Context,
    id: Id,
    options: BoxOptions,
) command.SemanticState {
    var sem = options.semantic_state;
    sem.disabled = sem.disabled or options.states.disabled;
    sem.focused = sem.focused or options.states.focus or (id != .none and ctx.focus == id);
    sem.invalid = sem.invalid or options.states.invalid;
    if (options.states.on) {
        switch (options.semantic) {
            .tab, .choice, .radio, .list_item, .menu_item, .tree_item, .row, .cell => {
                sem.selected = true;
            },
            .toggle, .checkbox, .button => {
                sem.on = true;
            },
            else => {
                if (!sem.selected) sem.on = true;
            },
        }
    }
    return sem;
}

/// Opens a box as `box_open` does, with the exact lengths of `exact`.
pub fn box_open_exact(ctx: *Context, id: Id, options: BoxOptions, exact: Exact) Error!void {
    const parent = ctx.scope.getLastOrNull() orelse .none;
    var declaration = box_declaration(ctx, options);
    if (exact.left) |left| declaration.layout.padding.left = left;
    if (exact.right) |right| declaration.layout.padding.right = right;
    if (exact.top) |top| declaration.layout.padding.top = top;
    if (exact.bottom) |bottom| declaration.layout.padding.bottom = bottom;
    if (exact.gap) |gap| declaration.layout.child_gap = gap;
    declaration.clip.child_offset.y = exact.offset_y;
    const value = if (options.accessible_value.len > 0)
        try ctx.add_text(options.accessible_value)
    else
        @import("event.zig").Span.empty;
    try ctx.open(id, declaration, .{
        .parent = parent,
        .semantic = options.semantic,
        .semantic_state = semantic_state_of(ctx, id, options),
        .label = try ctx.add_text(options.accessible_label),
        .value = value,
        .states = options.states,
        .color = options.fill,
        .border_color = options.border_color,
        .border = options.border,
        .radius = options.radius,
        .tag = try ctx.add_tag(id, options.tag),
    });
}

fn box_open_fill(ctx: *Context, id: Id, options: BoxOptions, fill: ?command.Rgba) Error!void {
    const parent = ctx.scope.getLastOrNull() orelse .none;
    const tag = try ctx.add_tag(id, options.tag);
    const value = if (options.accessible_value.len > 0)
        try ctx.add_text(options.accessible_value)
    else
        @import("event.zig").Span.empty;
    try ctx.open(id, box_declaration(ctx, options), .{
        .parent = parent,
        .semantic = options.semantic,
        .semantic_state = semantic_state_of(ctx, id, options),
        .label = try ctx.add_text(options.accessible_label),
        .value = value,
        .states = options.states,
        .color = options.fill,
        .fill_override = fill orelse options.fill_override,
        .border_color = options.border_color,
        .border_override = options.border_override,
        .border_dash = options.border_dash,
        .border = options.border,
        .radius = options.radius,
        .join = options.join,
        .composer_hill = options.composer_hill,
        .snap_fill_origin = options.snap_fill_origin,
        .popup_shadow = options.popup_shadow,
        .tag = tag,
    });
}
/// Opens a box; the elements until `box_end` are in it and in its id scope.
pub fn box_begin(ctx: *Context, src: SourceLocation, options: BoxOptions) Error!Id {
    const id = try ctx.make_id(src, options.key);
    try box_open(ctx, id, options);
    return id;
}

pub fn box_end(ctx: *Context) void {
    ctx.close();
}

/// A text in the open box.
pub fn label(ctx: *Context, src: SourceLocation, text: []const u8, options: LabelOptions) Error!Id {
    const id = try ctx.make_id(src, options.key);
    const parent = ctx.scope.getLastOrNull() orelse .none;
    const tag = try ctx.add_tag(id, options.tag);
    const no_link: @import("event.zig").Span = .empty;
    const link = if (options.link.len > 0) try ctx.add_text(options.link) else no_link;
    try ctx.text_element(id, text, .{
        .text_color = ctx.rgba_of(options.color),
        // The frame's text colors come from the user data (`code`), not from the layout's.
        .wrap_mode = switch (options.wrap) {
            .words => .words,
            .newlines => .newlines,
            .none => .none,
        },
        .text_alignment = switch (options.text_align) {
            .start => .left,
            .center => .center,
            .end => .right,
        },
    }, .{
        .parent = parent,
        .semantic = options.semantic orelse if (link.len > 0) .link else .text,
        .label = try ctx.add_text(options.accessible_label),
        .role = options.role,
        .type_style = options.type_style,
        .mods = options.mods,
        // Only a complete, unwrapped label can round its final advance.
        .text_width = if (options.wrap == .none) options.text_width else .advance,
        .ink_anchor = options.ink_anchor,
        .color = options.color,
        .ink_override = options.ink_override,
        .code = options.code,
        .text_opacity = options.opacity,
        .shine = options.shine,
        .icon = options.icon,
        .icon_size = options.icon_size,
        .rotation = options.rotation,
        .file_icon = options.file_icon,
        .link = link,
        .marks = if (options.marks.len > 0)
            try ctx.add_text(std.mem.sliceAsBytes(options.marks))
        else
            no_link,
        .tag = tag,
    });
    return id;
}

pub const InteractOptions = struct {
    /// How Tab reaches the element; null: Tab does not.
    tab: ?focus_file.TabKind = .stop,
    /// The place of the stop in its group (the declaration order breaks ties).
    tab_index: u16 = 0,
    disabled: bool = false,
    /// Take the left presses and releases as clicks; false for an element that reads them itself.
    click: bool = true,
    /// Take the focus from a press. False for a box whose controls come after this call: its
    /// owner calls `interact` again after them.
    focus: bool = true,
};

/// What an element answers in this frame: its events are taken before it draws, so the frame
/// shows what they changed.
pub const Interaction = struct {
    id: Id,
    /// From the last layout; null in the element's first frame.
    target: ?context.Target = null,
    hovered: bool = false,
    /// It holds the capture with the left button down.
    pressed: bool = false,
    focused: bool = false,
    /// Focused from the keyboard: the focus look shows.
    ring: bool = false,
    /// A left press and its release on it.
    clicked: bool = false,
    click_mods: @import("event.zig").Modifiers = .none,
    /// Enter or Space while it holds the focus.
    activated: bool = false,

    pub fn states(interaction: Interaction, on: bool, disabled: bool) States {
        return .{
            .hover = interaction.hovered,
            .active = interaction.pressed,
            .on = on,
            .focus = interaction.ring,
            .disabled = disabled,
        };
    }

    /// A click or a key activation.
    pub fn fired(interaction: Interaction) bool {
        return interaction.clicked or interaction.activated;
    }
};

/// The shared interaction of a component: its tab stop, the focus from a press (G3), the click
/// with the capture (G4), the hover and the press.
pub fn interact(ctx: *Context, src: SourceLocation, id: Id, options: InteractOptions) Error!Interaction {
    var result: Interaction = .{ .id = id };
    if (options.disabled) return result;
    if (ctx.ids.getPtr(id)) |decl| decl.pointer = true;
    if (options.tab) |kind| {
        const hit = try ctx.tab_stop(id, kind, options.tab_index);
        result.focused = hit.focused;
        result.ring = hit.ring;
        result.activated = hit.activated;
    }
    const target = ctx.target_of(id) orelse {
        ctx.note_unprobed_mount(id);
        return result;
    };
    result.target = target;
    if (options.focus and ctx.take_focus(target)) {
        result.focused = true;
        result.ring = false;
    }
    if (options.click) {
        if (click_modifiers(ctx, src, target)) |mods| {
            result.clicked = true;
            result.click_mods = mods;
        }
    }
    result.hovered = ctx.hovered(target);
    result.pressed = ctx.capture == id and ctx.pointer_down;
    return result;
}

/// The colors and the border of an element in `states`.
pub const Resolved = struct {
    states: States,
    look: style_file.Look,
    fill_override: ?command.Rgba = null,
    border: metrics.BorderKind,
    radius: metrics.Radius,

    /// A one-cell line has no room for a frame. Underline its label instead.
    pub fn focus_mark(resolved: Resolved, frame: *const Metrics) metrics.Modifiers {
        return .{ .underline = frame.unit == .cell and resolved.states.focus and
            resolved.border == .none };
    }

    pub fn text(resolved: Resolved) ColorToken {
        return if (resolved.look.text == .none) .text else resolved.look.text;
    }
};

pub fn resolve(ctx: *const Context, style_id: StyleId, padding: metrics.Space, states: States) Resolved {
    const style = ctx.options.theme.style_of(style_id);
    var look = style.resolve(states);
    const border = style.border_kind(&ctx.metrics, padding, states);
    // A one-line terminal control has no cells for a ring; use its focus fill instead.
    // A selected control keeps its selection fill.
    const cell_ring = ctx.metrics.unit == .cell and states.focus and border == .none;
    if (cell_ring and !states.on) {
        look.fill = .hover;
        look.fill_opacity = 255;
    }
    const theme = &ctx.options.theme;
    if (theme.source == .terminal) {
        // ANSI has no alpha. The ink takes the color of the tint, not an opaque fill.
        if (look.fill_opacity != 255) {
            if (!states.disabled) look.text = look.fill;
            look.fill = .clear;
        }
        look.fill_opacity = 255;
        look.text_opacity = 255;
    }
    return .{
        .states = states,
        .look = look,
        .fill_override = if (look.fill_opacity != 255) styled_fill(theme, look) else null,
        .border = border,
        .radius = style.radius,
    };
}

const HOVER_FADE_MS: u32 = 120;
const HOVER_FADE_KEY: u16 = 0xffff;

/// Only the hover fill moves. Resolve both endpoints with the other states intact so
/// selection, press, focus and disabled fills retain their normal precedence.
pub fn resolve_hover(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    style_id: StyleId,
    states: States,
) Error!Resolved {
    var result = resolve(ctx, style_id, .xs, states);
    const theme = &ctx.options.theme;
    const style = theme.style_of(style_id);
    if (!style.hover_fade or theme.source == .terminal) return result;
    var endpoint = states;
    endpoint.hover = false;
    const normal = style.resolve(endpoint);
    endpoint.hover = true;
    const hovered = style.resolve(endpoint);
    const from_color = styled_fill(theme, normal);
    const to_color = styled_fill(theme, hovered);
    if (std.meta.eql(from_color, to_color)) return result;
    const part = try @import("animation.zig").fade(
        ctx,
        src,
        id,
        HOVER_FADE_KEY,
        states.hover,
        HOVER_FADE_MS,
    );
    const endpoint_look = if (part == 0) normal else hovered;
    result.look.fill = endpoint_look.fill;
    result.look.fill_opacity = endpoint_look.fill_opacity;
    if (part == 0 or part == 1) {
        result.fill_override = if (endpoint_look.fill_opacity != 255)
            styled_fill(theme, endpoint_look)
        else
            null;
        return result;
    }

    // Keep the hue of the visible endpoint when fading to or from no fill.
    var from = from_color;
    var to = to_color;
    if (normal.fill == .none) from = .{ .r = to.r, .g = to.g, .b = to.b };
    if (hovered.fill == .none) {
        to = .{ .r = from.r, .g = from.g, .b = from.b };
        result.look.fill = normal.fill;
    }
    result.fill_override = .{
        .r = blend_channel(from.r, to.r, part),
        .g = blend_channel(from.g, to.g, part),
        .b = blend_channel(from.b, to.b, part),
        .a = blend_channel(from.a, to.a, part),
    };
    return result;
}

fn styled_fill(theme: *const command.Theme, look: style_file.Look) command.Rgba {
    var fill = theme.rgba(look.fill);
    const product = @as(u16, fill.a) * look.fill_opacity;
    fill.a = @intCast(@divTrunc(product + 127, 255));
    return fill;
}

fn blend_channel(from: u8, to: u8, part: f32) u8 {
    const start: f32 = @floatFromInt(from);
    const end: f32 = @floatFromInt(to);
    return @intFromFloat(@round(start + (end - start) * part));
}

/// A box with the look of `resolved`; the rest of `options` as given.
pub fn styled_open(ctx: *Context, id: Id, resolved: Resolved, options: BoxOptions) Error!void {
    var with_style = options;
    with_style.states = resolved.states;
    with_style.fill = resolved.look.fill;
    with_style.border = resolved.border;
    with_style.border_color = if (resolved.look.border == .none) .border else resolved.look.border;
    with_style.radius = resolved.radius;
    try box_open_fill(ctx, id, with_style, resolved.fill_override);
}

/// The height of a control of `size`: fixed in pixels, one line (fit) in cells.
pub fn control_sizing(frame: *const Metrics, size: metrics.ControlSize) Sizing {
    if (frame.unit == .cell) return .fit;
    return .{ .fixed = frame.control_height(size) };
}

/// Takes the left presses and releases of `target` in time order; true when a release ends a
/// press inside the target's visible box. The press takes the capture (G4); the focus comes
/// from the focus event before it (G3).
pub fn clicked(ctx: *Context, src: SourceLocation, target: context.Target) bool {
    return click_modifiers(ctx, src, target) != null;
}

fn click_modifiers(
    ctx: *Context,
    src: SourceLocation,
    target: context.Target,
) ?@import("event.zig").Modifiers {
    var result: ?@import("event.zig").Modifiers = null;
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left) continue;
        if (mouse.action == .release and ctx.capture != target.id) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, src);
        switch (mouse.action) {
            .press => ctx.capture_set(target.id),
            .release => {
                ctx.capture_release(target.id);
                if (!target.reach().contains(mouse.position)) continue;
                result = mouse.mods;
            },
        }
    }
    return result;
}
