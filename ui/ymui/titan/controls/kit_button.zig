//! Button: a text button with a leading and a trailing icon and a loading spinner, in the
//! variants and control sizes (Compact 18 / Default 22 / Medium 28 / Large 32). It reads its
//! events before it draws (`element.interact`); Enter or Space fires it while it holds the
//! focus, and the focus ring shows after Tab only. A disabled or loading button takes no event
//! and no tab stop. `Button.new(name)` is the element; `draw` the same button for a begin/end
//! screen; `wide` the toolbar inset (wide side padding, the medium height, the subtle look).

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const progress = @import("../content/progress.zig");
const Spinner = @import("../content/spinner.zig");
const style_file = @import("ymui").style;
const themes = @import("ymui").themes;
const tooltip_file = @import("../overlays/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Key = id_file.Key;
const ControlSize = metrics.ControlSize;
const StyleId = style_file.StyleId;
const SourceLocation = std.lang.SourceLocation;
const Window = elements.Window;

pub const Variant = style_file.ButtonVariant;

/// The inner space of the box.
pub const Inset = enum(u8) {
    /// The side padding of the control size, plus the resting border in pixels.
    control,
    /// The wide side padding of a toolbar button and a wider gap between icon and text.
    wide,
    /// The compact pill side padding (`Space.row_gap`, 10 px at scale 1).
    pill,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// Null: secondary, or subtle with the wide inset.
    variant: ?Variant = null,
    /// Null: default, or medium with the wide inset.
    size: ?ControlSize = null,
    inset: Inset = .control,
    role: metrics.TextRole = .ui,
    /// The icon before the text.
    icon: command.Icon = .none,
    /// The icon after the text.
    trailing_icon: command.Icon = .none,
    /// A spinner replaces the leading icon. Loading does not fire.
    loading: bool = false,
    /// The chosen look (a pressed toolbar button).
    on: bool = false,
    disabled: bool = false,
    /// As wide as its parent.
    full_width: bool = false,
    /// False: Tab does not stop on it.
    tab: bool = true,
    tab_index: u16 = 0,
    /// Underline the text at rest too: a link beside text whose color is near its own.
    underline: bool = false,
    /// Optional shortcut badge text (`.kbd`), e.g. `"⌘↵"`. On `.primary` buttons, uses the
    /// high-contrast `btn_primary_kbd_fg` token across all themes (spec 1.1).
    shortcut: []const u8 = "",
    /// Optional hit from a caller that manages focus. Its ID must be registered in this scope
    /// by `ctx.make_id`; the button does not read events or use `key` in this case.
    interaction: ?element.Interaction = null,
};

pub fn new(name: []const u8) Element {
    return elements.widget(.{ .lower = lower, .data = 0 })
        .id(name)
        .style(.filled)
        .size(.default)
        .focusable()
        .semantic(.button);
}

pub fn primary(name: []const u8) Element {
    return new(name).primary();
}

pub fn secondary(name: []const u8) Element {
    return new(name).secondary();
}

pub fn subtle(name: []const u8) Element {
    return new(name).subtle();
}

pub fn danger(name: []const u8) Element {
    return new(name).danger();
}

pub fn link(name: []const u8) Element {
    return new(name).link();
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const inert = meta.disabled or meta.loading;
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = inert,
        .tab_index = meta.tab_index,
    });
    const fired = try draw(ctx, @src(), meta.label, .{
        .tag = meta.tag,
        .variant = .of(meta.style),
        .size = meta.control_size,
        .icon = meta.icon,
        .trailing_icon = meta.trailing_icon,
        .loading = meta.loading,
        .on = meta.selected,
        .disabled = meta.disabled,
        .full_width = meta.width == .grow,
        .tab_index = meta.tab_index,
        .interaction = hit,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.Tooltip.new(id)
            .text(meta.tooltip_text)
            .with(meta.tooltip_options)
            .show(ctx);
    }
    try @import("../components.zig").queue_hit_events(ctx, window, meta, id, hit, fired);
}

/// `draw` with the wide inset.
pub fn wide(ctx: *Context, src: SourceLocation, text: []const u8, options: Options) Error!bool {
    var with_inset = options;
    with_inset.inset = .wide;
    return draw(ctx, src, text, with_inset);
}

/// A button with a text, in the height of its size. True on a click (a left press and its
/// release on it) and on Enter or Space while it holds the focus; never while loading.
pub fn draw(ctx: *Context, src: SourceLocation, text: []const u8, options: Options) Error!bool {
    assert(text.len > 0);
    const is_wide = options.inset == .wide;
    const is_pill = options.inset == .pill;
    const variant = options.variant orelse if (is_wide or is_pill) Variant.subtle else .secondary;
    const size = options.size orelse if (is_wide) ControlSize.medium else .default;
    const inert = options.disabled or options.loading;
    const hit = try interaction_of(ctx, src, options.key, options.interaction, .{
        .tab = if (options.tab) .stop else null,
        .disabled = inert,
        .tab_index = options.tab_index,
    });
    const id = hit.id;
    // A loading danger button keeps its normal tint. It is still disabled for input.
    const disabled_look = options.disabled or (options.loading and variant != .danger);
    const states = hit.states(options.on, disabled_look);
    const style_id = variant.style();
    var resolved = try element.resolve_hover(ctx, src, id, style_id, states);
    const pixel = ctx.metrics.unit == .pixel;
    const is_targino = pixel and std.meta.eql(
        ctx.options.theme.colors,
        themes.theme(.targino).colors,
    );
    const need_sem = pixel and
        ((!disabled_look and (variant == .primary or
            (is_targino and (variant == .danger or variant == .secondary)))) or
            options.shortcut.len > 0);
    const sem_opt: ?themes.SemanticTokens = if (need_sem)
        themes.tokens_of(&ctx.options.theme)
    else
        null;
    var border_override: ?command.Rgba = null;
    var ink_override: ?command.Rgba = null;
    if (pixel and !disabled_look) {
        if (variant == .primary) {
            const sem = sem_opt.?;
            if (!states.active) {
                resolved.fill_override = if (states.hover)
                    sem.btn_primary_hover_bg
                else
                    sem.btn_primary_bg;
                ink_override = if (states.hover) sem.btn_primary_hover_fg else sem.btn_primary_fg;
            }
            if (!states.focus) {
                resolved.border = .thin;
                border_override = if (states.hover or states.active)
                    sem.btn_primary_hover_border
                else
                    sem.btn_primary_border;
            }
        } else if (is_targino and variant == .danger) {
            const sem = sem_opt.?;
            if (!states.active) {
                resolved.fill_override = if (states.hover)
                    sem.btn_danger_hover_bg
                else
                    sem.btn_danger_bg;
                ink_override = if (states.hover) sem.btn_danger_hover_fg else sem.btn_danger_fg;
            }
            if (!states.focus) {
                resolved.border = .thin;
                border_override = if (states.hover or states.active)
                    sem.btn_danger_hover_border
                else
                    sem.btn_danger_border;
            }
        } else if (is_targino and variant == .secondary) {
            const sem = sem_opt.?;
            if (!states.active) {
                resolved.fill_override = if (states.hover)
                    sem.btn_sec_hover_bg
                else
                    sem.btn_sec_bg;
                ink_override = if (states.hover) sem.btn_sec_hover_fg else sem.btn_sec_fg;
            }
            if (!states.focus) {
                resolved.border = .thin;
                border_override = if (states.hover or states.active)
                    sem.btn_sec_hover_border
                else
                    sem.btn_sec_border;
            }
        }
    }
    const height = ctx.metrics.control_height(size);
    const control_pad: metrics.Space = switch (size) {
        .compact => .sm,
        .default => .toolbar_pad,
        .medium, .large => .md,
    };
    // The frame overlays the edge in pixels, so the focus ring never moves the content. The
    // resting border joins the side padding so framed and frameless buttons share one inset.
    try element.styled_open(ctx, id, resolved, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = text,
        .width = if (options.full_width) .grow else .fit,
        .height = if (pixel) .{ .fixed = height } else .fit,
        .padding = if (pixel) .none else .xs,
        .padding_x = switch (options.inset) {
            .control => control_pad,
            .wide => if (pixel) .lg else null,
            .pill => if (pixel) .row_gap else null,
        },
        .pad_border_x = if (is_wide or is_pill)
            .none
        else
            ctx.options.theme.style_of(style_id).border,
        .gap = if (is_wide) .toolbar_pad else .sm,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
        .border_override = border_override,
    });
    const icon_size: command.IconSize = if (is_wide) .medium else progress.icon_size_of(size);
    const leading: command.Icon = if (options.loading) .loader_circle else options.icon;
    if (leading != .none) {
        const face: ?Spinner.Face = if (options.loading)
            Spinner.face(ctx, src, Spinner.PERIOD_MS)
        else
            null;
        _ = try element.label(ctx, src, if (face) |f| f.glyph else leading.glyph(), .{
            .key = .{ .text = "leading" },
            .color = resolved.text(),
            .ink_override = ink_override,
            .opacity = resolved.look.text_opacity,
            .icon = leading,
            .rotation = if (face) |f| f.rotation else 0,
            .icon_size = icon_size,
            .wrap = .none,
        });
    }
    var mods = resolved.focus_mark(&ctx.metrics);
    if (options.underline or (variant == .link and hit.hovered)) mods.underline = true;
    _ = try element.label(ctx, src, text, .{
        .role = options.role,
        .color = resolved.text(),
        .ink_override = ink_override,
        .opacity = resolved.look.text_opacity,
        .mods = mods,
        .wrap = .none,
    });
    if (options.shortcut.len > 0) {
        const on_primary = variant == .primary and !disabled_look;
        const kbd_bg: ?command.Rgba = if (sem_opt) |sem|
            (if (on_primary) sem.btn_primary_kbd_bg else sem.badge_neutral_bg)
        else
            null;
        const kbd_border: ?command.Rgba = if (sem_opt) |sem|
            (if (on_primary) sem.btn_primary_kbd_border else sem.badge_neutral_border)
        else
            null;
        const kbd_fg: ?command.Rgba = if (sem_opt) |sem|
            (if (on_primary) sem.btn_primary_kbd_fg else sem.badge_neutral_fg)
        else
            null;
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .text = "kbd" },
            .padding_x = .xs,
            .radius = .chip,
            .fill = if (on_primary) .accent_active else .raised,
            .fill_override = kbd_bg,
            .border = if (pixel) .thin else .none,
            .border_color = if (on_primary) .accent else .border,
            .border_override = kbd_border,
            .align_y = .center,
            .overlay_border = true,
        });
        _ = try element.label(ctx, @src(), options.shortcut, .{
            .role = .mono,
            .color = if (on_primary) .accent_ink else resolved.text(),
            .ink_override = kbd_fg,
            .opacity = resolved.look.text_opacity,
            .wrap = .none,
        });
        element.box_end(ctx);
    }
    if (options.trailing_icon != .none) {
        _ = try element.label(ctx, src, options.trailing_icon.glyph(), .{
            .key = .{ .text = "trailing" },
            .color = resolved.text(),
            .ink_override = ink_override,
            .opacity = resolved.look.text_opacity,
            .icon = options.trailing_icon,
            .icon_size = icon_size,
            .wrap = .none,
        });
    }
    ctx.close();
    if (inert) assert(!hit.fired());
    return hit.fired();
}

/// A faint small text in the height of its row, with no frame: an action that sits in a line of
/// content. It reads `key`, `tag`, `disabled`, `tab` and `tab_index` of `options`.
pub fn draw_inline(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    options: Options,
) Error!bool {
    assert(text.len > 0);
    const hit = try interaction_of(ctx, src, options.key, options.interaction, .{
        .tab = if (options.tab) .stop else null,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    const pixel = ctx.metrics.unit == .pixel;
    const active_hover = pixel and hit.hovered and !options.disabled;
    const fg: command.ColorToken = if (options.disabled)
        .faint
    else if (hit.hovered) .text else .faint_text;
    const has_icon = pixel and options.icon != .none;
    try element.box_open(ctx, hit.id, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = text,
        .height = .grow,
        .padding_x = if (pixel) .sm else .none,
        .gap = if (has_icon) .xs else .none,
        .align_y = .center,
        .fill = if (active_hover) .hover else .none,
        .radius = if (active_hover) .inner else .none,
    });
    if (has_icon) {
        _ = try element.label(ctx, src, options.icon.glyph(), .{
            .key = .{ .text = "icon" },
            .color = fg,
            .icon = options.icon,
            .icon_size = .small,
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, src, text, .{
        .role = .small,
        .color = fg,
        .wrap = .none,
    });
    ctx.close();
    return hit.fired();
}

/// The input of a button: the `supplied` hit, or the events of the id that `src` and `key`
/// give. A disabled button takes none.
pub fn interaction_of(
    ctx: *Context,
    src: SourceLocation,
    key: Key,
    supplied: ?element.Interaction,
    options: element.InteractOptions,
) Error!element.Interaction {
    if (supplied) |hit| {
        const decl = ctx.ids.get(hit.id) orelse unreachable;
        assert(decl.parent == (ctx.scope.getLastOrNull() orelse .none));
        return if (options.disabled) .{ .id = hit.id } else hit;
    }
    const id = try ctx.make_id(src, key);
    return element.interact(ctx, src, id, options);
}
