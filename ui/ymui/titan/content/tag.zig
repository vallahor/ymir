//! Tag: a chip with a short label, optional tone, optional close button and optional click action.
//! `Tag.new("Zig", .accent)` draws a closable chip whose close button fires `.on_click`;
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
};

pub const ElementOptions = struct {
    tone: Tone = .neutral,
    style: Style = .chip,
    clickable: bool = false,
    removable: bool = true,
    remove_tag: []const u8 = "",
    remove_label: []const u8 = "Remove tag",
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

/// A closable tag in element form; its close button fires `.on_click`.
pub fn new(text: []const u8, tone: Tone) Element {
    return closable(text, .{ .tone = tone });
}

/// A closable or configurable tag in element form.
pub fn closable(text: []const u8, options: ElementOptions) Element {
    assert(text.len > 0);
    const window = elements.active_window();
    const index = window.alloc_slot(TagSlot, .{ .text = text, .options = options }) orelse
        return .none;
    return elements.widget(.{ .lower = lower, .data = index }).label(text);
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
    });
    const fired = if (slot.options.clickable) res.clicked else res.removed;
    if (meta.click != .none and fired) {
        try window.queue(meta.click, .{ .click = .{} });
    }
}

/// Draws a chip whose optional body click and close button report activation in `Result`.
pub fn draw(ctx: *Context, src: SourceLocation, text: []const u8, options: Options) Error!Result {
    assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    var clicked = false;
    var look: element.Resolved = undefined;
    if (options.clickable) {
        const hit = try element.interact(ctx, src, id, .{
            .tab = .stop,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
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
    if (options.tone != .neutral and !options.disabled) {
        look.look.text = badge_file.tone_color(options.tone);
        look.look.border = badge_file.tone_color(options.tone);
    }
    const pad_x: metrics.Space = if (ctx.metrics.unit == .cell and !options.removable)
        .none
    else
        .md;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = if (options.clickable) .button else .group,
        .accessible_label = text,
        .height = badge_file.chip_height(ctx),
        .padding_x = pad_x,
        .align_y = .center,
        .overlay_border = true,
        .gap = .sm,
    });
    defer ctx.close();
    const role = options.role orelse .small;
    var buffer: [cut_label.LINE_BYTES_MAX]u8 = undefined;
    const shown: cut_label.Cut = if (options.cut)
        cut_label.cut_end(ctx, role, text, ctx.metrics.px(TEXT_WIDTH_MAX, TEXT_CELLS_MAX), &buffer)
    else
        .{ .text = text, .cut = false };
    const tip = if (options.tooltip_text.len == 0 and shown.cut) text else options.tooltip_text;
    if (tip.len > 0) {
        try tooltip_file.Tooltip.new(id)
            .text(tip)
            .with(options.tooltip_options)
            .show(ctx);
    }
    if (options.file_icon != null or options.icon != .none) {
        _ = try element.label(ctx, @src(), options.icon.glyph(), .{
            .icon = options.icon,
            .file_icon = options.file_icon,
            .icon_size = ICON_SIZE,
            .color = look.text(),
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, src, shown.text, .{
        .role = role,
        .color = look.text(),
        .wrap = .none,
    });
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
    return .{ .id = id, .clicked = clicked, .removed = removed };
}
