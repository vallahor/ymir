//! Tag: a chip with a short label, optional tone, optional close button and optional click action.
//! `Tag.new("Zig", .accent)` draws a closable chip (`.on_close`, or `.on_click` fallback);
//! `Tag.chip("status_skills", label)` draws a clickable chip without a close button.
//! `Tag.draw(ctx, @src(), text, options)` is the same widget in begin/end code.

const std = @import("std");
const IconButton = @import("../controls/icon_button.zig");
const badge_file = @import("badges.zig");
const cut_label = @import("cut_label.zig");
const command = @import("ymui").command;
const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const style_file = @import("ymui").style;
const themes = @import("ymui").themes;
const tooltip_file = @import("../overlays/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const Tone = badge_file.Tone;
const Window = elements.Window;

/// The icon size shared by every chip (12 logical px at scale 1).
pub const ICON_SIZE = badge_file.CHIP_ICON_SIZE;

pub const ChipKind = badge_file.ChipKind;
pub const ChipState = badge_file.ChipState;

pub const LABEL_EAGER_REQUESTED = "Eager · Source requested";
pub const LABEL_EAGER_INCLUDED = "Eager · Source included";
pub const LABEL_DEFERRED = "Deferred · Read on demand; no source loaded";
pub const LABEL_LOOKUP_FAILED = "Lookup failed";

/// The widest text of a chip with `cut`: logical pixels, and cells.
const TEXT_WIDTH_MAX = 240;
const TEXT_CELLS_MAX = 32;

pub const Style = enum(u8) { chip, subtle };

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    tone: Tone = .neutral,
    style: Style = .chip,
    /// Null: `.small`.
    role: ?metrics.TextRole = null,
    disabled: bool = false,
    on: bool = false,
    tab_index: u16 = 0,
    clickable: bool = false,
    removable: bool = true,
    remove_tag: []const u8 = "",
    remove_label: []const u8 = "Remove tag",
    /// The full text of a cut chip shows in a tooltip when this is empty.
    tooltip_text: []const u8 = "",
    tooltip_options: tooltip_file.Options = .{},
    /// A glyph before the text.
    icon: command.Icon = .none,
    /// The icon of a file type before the text, in place of `icon`.
    file_icon: ?command.FileIcon = null,
    /// Cut a text that is wider than `TEXT_WIDTH_MAX`, so that a path or a branch does not fill
    /// the row.
    cut: bool = false,
    /// When set, renders using the unified inline chip primitive (22px height, 7px radius,
    /// proportional UI font, ellipsis truncation, 12px semantic-colored icon, eager/failed state).
    chip_kind: ?ChipKind = null,
    chip_state: ChipState = .normal,
    /// When `chip_state == .eager`, switches the default tooltip from requested to included.
    eager_included: bool = false,
    /// Optional custom truncation width in the frame's unit.
    max_width: ?f32 = null,
};

/// Options for the unified inline chip primitive (`draw_inline_chip` / `inline_chip`).
pub const InlineChipOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    state: ChipState = .normal,
    eager_included: bool = false,
    disabled: bool = false,
    on: bool = false,
    tab_index: u16 = 0,
    clickable: bool = false,
    removable: bool = false,
    remove_tag: []const u8 = "",
    remove_label: []const u8 = "Remove chip",
    tooltip_text: []const u8 = "",
    tooltip_options: tooltip_file.Options = .{},
    file_icon: ?command.FileIcon = null,
    /// Override the default semantic icon of `ChipKind` when not `.none`.
    icon: command.Icon = .none,
    max_width: ?f32 = null,
};

pub const ElementOptions = struct {
    tone: Tone = .neutral,
    style: Style = .chip,
    clickable: bool = false,
    removable: bool = true,
    remove_tag: []const u8 = "",
    remove_label: []const u8 = "Remove tag",
    chip_kind: ?ChipKind = null,
    chip_state: ChipState = .normal,
    eager_included: bool = false,
    icon: command.Icon = .none,
    file_icon: ?command.FileIcon = null,
    max_width: ?f32 = null,
};

pub const Result = struct {
    id: Id = .none,
    clicked: bool = false,
    removed: bool = false,
};

const TagSlot = struct {
    text: []const u8,
    options: ElementOptions,
};

const REMOVE_KEY: Key = .{ .number = 1 };

/// The close button's focus target before the tag is drawn.
pub fn remove_id(parent: Id, src: SourceLocation, key: Key) Id {
    const tag_id = id_file.make(parent, src, key);
    return id_file.make(tag_id, src, REMOVE_KEY);
}

/// A closable tag in element form; its close button fires `.on_close` (or `.on_click`).
pub fn new(text: []const u8, tone: Tone) Element {
    return closable(text, .{ .tone = tone });
}

/// A closable or configurable tag in element form; attach `.on_click` and/or `.on_close`.
pub fn closable(text: []const u8, options: ElementOptions) Element {
    assert(text.len > 0);
    const window = elements.active_window();
    const index = window.alloc_slot(TagSlot, .{ .text = text, .options = options }) orelse
        return .none;
    return elements.widget(.{ .lower = lower, .data = index }).label(text);
}

/// A unified inline chip in element form (spec 1.2: 22px height, 7px radius, proportional UI
/// font, ellipsis truncation, 12px semantic icon, eager `@` badge, and `Lookup failed` state).
/// Attach `.on_click` for body activation and `.on_close` for the close button.
pub fn inline_chip(
    name: []const u8,
    text: []const u8,
    kind: ChipKind,
    options: InlineChipOptions,
) Element {
    assert(text.len > 0);
    const window = elements.active_window();
    const index = window.alloc_slot(TagSlot, .{
        .text = text,
        .options = .{
            .clickable = options.clickable,
            .removable = options.removable,
            .remove_tag = options.remove_tag,
            .remove_label = options.remove_label,
            .chip_kind = kind,
            .chip_state = options.state,
            .eager_included = options.eager_included,
            .icon = options.icon,
            .file_icon = options.file_icon,
            .max_width = options.max_width,
        },
    }) orelse return .none;
    var el = elements.widget(.{ .lower = lower, .data = index })
        .id(name)
        .label(text)
        .tag(options.tag)
        .disabled(options.disabled)
        .selected(options.on);
    if (options.tooltip_text.len > 0) el = el.tooltip(options.tooltip_text);
    if (options.clickable) el = el.focusable().semantic(.button);
    return el;
}

/// Draws a unified inline chip in begin/end code (spec 1.2).
pub fn draw_inline_chip(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    kind: ChipKind,
    options: InlineChipOptions,
) Error!Result {
    return draw(ctx, src, text, .{
        .key = options.key,
        .tag = options.tag,
        .tone = if (options.state == .failed) .danger else .neutral,
        .disabled = options.disabled,
        .on = options.on,
        .tab_index = options.tab_index,
        .clickable = options.clickable,
        .removable = options.removable,
        .remove_tag = options.remove_tag,
        .remove_label = options.remove_label,
        .tooltip_text = options.tooltip_text,
        .tooltip_options = options.tooltip_options,
        .icon = options.icon,
        .file_icon = options.file_icon,
        .cut = true,
        .chip_kind = kind,
        .chip_state = options.state,
        .eager_included = options.eager_included,
        .max_width = options.max_width,
    });
}

/// A clickable non-removable chip in element form; activating the chip fires `.on_click`.
pub fn chip(name: []const u8, text: []const u8) Element {
    assert(text.len > 0);
    const window = elements.active_window();
    const index = window.alloc_slot(TagSlot, .{
        .text = text,
        .options = .{ .clickable = true, .removable = false },
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index })
        .id(name)
        .label(text)
        .focusable()
        .semantic(.button);
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(TagSlot, window.widget_of(node).data).*;
    const res = try draw(ctx, @src(), slot.text, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .tone = slot.options.tone,
        .style = slot.options.style,
        .role = if (meta.role_set) meta.role else null,
        .disabled = meta.disabled,
        .on = meta.selected,
        .tab_index = meta.tab_index,
        .clickable = slot.options.clickable,
        .removable = slot.options.removable,
        .remove_tag = slot.options.remove_tag,
        .remove_label = slot.options.remove_label,
        .tooltip_text = meta.tooltip_text,
        .tooltip_options = meta.tooltip_options,
        .icon = slot.options.icon,
        .file_icon = slot.options.file_icon,
        .cut = slot.options.chip_kind != null,
        .chip_kind = slot.options.chip_kind,
        .chip_state = slot.options.chip_state,
        .eager_included = slot.options.eager_included,
        .max_width = slot.options.max_width,
    });
    if (res.clicked and meta.click != .none) {
        try window.queue(meta.click, .{ .click = .{} });
    }
    if (res.removed) {
        if (meta.close != .none) {
            try window.queue(meta.close, .{ .closed = null });
        } else if (!slot.options.clickable and meta.click != .none) {
            try window.queue(meta.click, .{ .click = .{} });
        }
    }
}

/// Draws a chip whose optional body click and close button report activation in `Result`.
pub fn draw(ctx: *Context, src: SourceLocation, text: []const u8, options: Options) Error!Result {
    assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    var clicked = false;
    var hit: element.Interaction = .{ .id = id };
    var look: element.Resolved = undefined;
    if (options.clickable) {
        hit = try element.interact(ctx, src, id, .{
            .tab = .stop,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
            .click = !options.removable,
        });
        clicked = hit.fired();
        const states = hit.states(options.on, options.disabled);
        const style_id: style_file.StyleId = switch (options.style) {
            .chip => .chip,
            .subtle => .subtle,
        };
        look = try element.resolve_hover(ctx, src, id, style_id, states);
        if (ctx.metrics.unit == .cell) look.border = .none;
    } else {
        look = badge_file.chip_look(ctx, options.disabled);
    }
    const pixel = ctx.metrics.unit == .pixel;
    const is_failed = options.chip_state == .failed;
    const effective_tone: Tone = if (is_failed) .danger else options.tone;
    if (effective_tone != .neutral and !options.disabled) {
        look.look.text = badge_file.tone_ink(effective_tone);
        look.look.border = badge_file.tone_color(effective_tone);
    }
    var border_override: ?command.Rgba = null;
    var ink_override: ?command.Rgba = null;
    var icon_ink_override: ?command.Rgba = null;
    const sem_opt: ?themes.SemanticTokens = if (pixel and !options.disabled)
        themes.tokens_of(&ctx.options.theme)
    else
        null;
    if (sem_opt) |sem| {
        if (options.chip_kind != null) look.radius = .chip;
        if (is_failed) {
            const danger_bc = badge_file.badge_colors(.danger, sem);
            look.fill_override = danger_bc.bg;
            border_override = danger_bc.border;
            ink_override = danger_bc.fg;
            icon_ink_override = danger_bc.fg;
        } else if (options.chip_kind) |kind| {
            if (kind == .image) {
                look.fill_override = if (look.states.hover)
                    sem.img_chip_hover_bg
                else
                    sem.img_chip_bg;
                border_override = sem.img_chip_border;
                ink_override = sem.img_chip_fg;
            } else if (effective_tone != .neutral) {
                const bc = badge_file.badge_colors(effective_tone, sem);
                look.fill_override = bc.bg;
                border_override = bc.border;
                ink_override = bc.fg;
            }
            icon_ink_override = kind.icon_color(sem);
        }
    }
    const chip_height = if (options.chip_kind != null)
        badge_file.inline_chip_height(ctx)
    else
        badge_file.chip_height(ctx);
    const pad_x: metrics.Space = if (ctx.metrics.unit == .cell and !options.removable)
        .none
    else if (options.chip_kind != null)
        .sm
    else
        .md;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = if (options.clickable) .button else .group,
        .accessible_label = text,
        .height = chip_height,
        .padding_x = pad_x,
        .align_y = .center,
        .overlay_border = true,
        .border_override = border_override,
        .gap = if (options.chip_kind != null) .xs else .sm,
    });
    defer ctx.close();
    const role = options.role orelse .small;
    var buffer: [cut_label.LINE_BYTES_MAX]u8 = undefined;
    const should_cut = options.cut or options.chip_kind != null;
    const max_w = options.max_width orelse ctx.metrics.px(TEXT_WIDTH_MAX, TEXT_CELLS_MAX);
    const shown: cut_label.Cut = if (should_cut)
        cut_label.cut_end(ctx, role, text, max_w, &buffer)
    else
        .{ .text = text, .cut = false };
    const default_state_tip: []const u8 = switch (options.chip_state) {
        .failed => LABEL_LOOKUP_FAILED,
        .eager => if (options.eager_included) LABEL_EAGER_INCLUDED else LABEL_EAGER_REQUESTED,
        .deferred => LABEL_DEFERRED,
        .normal => "",
    };
    const tip = if (options.tooltip_text.len > 0)
        options.tooltip_text
    else if (default_state_tip.len > 0)
        default_state_tip
    else if (shown.cut)
        text
    else
        "";
    if (tip.len > 0) {
        try tooltip_file.Tooltip.new(id)
            .text(tip)
            .with(options.tooltip_options)
            .show(ctx);
    }
    const lead_icon: command.Icon = if (is_failed)
        .circle_alert
    else if (options.icon != .none)
        options.icon
    else if (options.chip_kind) |kind|
        kind.icon()
    else
        .none;
    if (options.file_icon != null or lead_icon != .none) {
        _ = try element.label(ctx, @src(), lead_icon.glyph(), .{
            .icon = lead_icon,
            .file_icon = if (is_failed) null else options.file_icon,
            .icon_size = ICON_SIZE,
            .color = look.text(),
            .ink_override = icon_ink_override orelse ink_override,
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, src, shown.text, .{
        .role = role,
        .color = look.text(),
        .ink_override = ink_override,
        .wrap = .none,
    });
    if (options.chip_state == .eager and !options.disabled) {
        const tool_bc: ?badge_file.BadgeColors = if (sem_opt) |sem|
            badge_file.tool_badge_colors(sem)
        else
            null;
        _ = try element.box_begin(ctx, @src(), .{
            .padding_x = .xs,
            .radius = .chip,
            .fill = .raised,
            .fill_override = if (tool_bc) |bc| bc.bg else null,
            .border = if (pixel) .thin else .none,
            .border_color = .tool,
            .border_override = if (tool_bc) |bc| bc.border else null,
            .align_y = .center,
            .overlay_border = true,
        });
        _ = try element.label(ctx, @src(), "@", .{
            .role = .small,
            .color = .tool,
            .ink_override = if (tool_bc) |bc| bc.fg else null,
            .wrap = .none,
        });
        element.box_end(ctx);
    }
    if (is_failed and !options.disabled) {
        _ = try element.label(ctx, @src(), "!", .{
            .role = .small,
            .color = .danger,
            .ink_override = if (sem_opt) |sem| sem.badge_danger_fg else null,
            .wrap = .none,
        });
    }
    const removed = if (options.removable)
        try IconButton.button(ctx, src, .close, .{
            .key = REMOVE_KEY,
            .tag = options.remove_tag,
            .size = .compact,
            .icon_size = ICON_SIZE,
            .accessible_label = options.remove_label,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        })
    else
        false;
    // When both clickable and removable, evaluate body click after the close button so
    // clicking `x` claims pointer capture first and does not also activate the chip body.
    if (options.clickable and options.removable and !removed) {
        if (hit.target) |target| {
            clicked = clicked or element.clicked(ctx, src, target);
        }
    }
    return .{ .id = id, .clicked = clicked and !removed, .removed = removed };
}
