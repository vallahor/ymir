//! Clipboard: a copy button with feedback owned by the UI, not the caller. A click, Enter or
//! Space copies the value and shows the check or "Copied" label for `FEEDBACK_MS`.
//! `Clipboard.new(path).tag("copy")` copies its label text; `Clipboard.action(value, label)`
//! draws a text-only notice action.

const std = @import("std");
const Button = @import("kit_button.zig");
const IconButton = @import("icon_button.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const tooltip_file = @import("../overlays/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Icon = command.Icon;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const Window = elements.Window;

/// How long copy feedback ("Copied" / check icon) stays visible everywhere.
pub const FEEDBACK_MS: u64 = 1_500;
/// Shared tag on the outer wrapper of every Clipboard instance.
pub const COMPONENT_TAG = "clipboard";

const FEEDBACK_SLOT: u32 = 1;
const BUTTON_KEY: Key = .{ .number = 1 };

pub const Look = enum(u8) {
    /// IconButton (default) or subtle Button with icon + label when `show_label = true`.
    control,
    /// Full-height text-only action in pixels (accent, hover strong), Button in cells (ToastCard).
    action_text,
    /// Faint small text button (hover text), full row height, no tab stop (tool output bar).
    inline_text,
    /// Square transparent button of exact `side` with a muted icon (message footer, A8).
    plain_icon,
};

pub const Feedback = enum(u8) {
    /// Replaces the icon (`.check`) and/or button label (`copied_label`).
    replace,
    /// Shows small `copied_label` text before the button while active, plus `copied_icon`.
    beside_before,
    /// Shows small `copied_label` text after the button while active, plus `copied_icon`.
    beside_after,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab: bool = true,
    tab_index: u16 = 0,
    look: Look = .control,
    feedback: Feedback = .replace,
    size: metrics.ControlSize = .default,
    /// Required for `.plain_icon`.
    side: f32 = 0,
    icon: Icon = .copy,
    copied_icon: Icon = .check,
    icon_size: ?command.IconSize = null,
    /// Show the label beside the icon in `.control` look, instead of using it only for tooltip.
    show_label: bool = false,
    label: []const u8 = "Copy",
    copied_label: []const u8 = "Copied",
    /// Null: defaults to `label` in `.control` icon mode, empty otherwise.
    tooltip_text: ?[]const u8 = null,
    /// Null: defaults to `copied_label` in `.control` icon mode, empty otherwise.
    copied_tooltip: ?[]const u8 = null,
    tooltip_options: tooltip_file.Options = .{},
    /// Gap between the beside feedback label and the button.
    gap: metrics.Space = .sm,
    copied_color: command.ColorToken = .text,
};

const ActionSlot = struct {
    value: []const u8,
    label: []const u8,
};

/// `value` is the text to copy.
pub fn new(value: []const u8) Element {
    return elements.widget(.{ .lower = lower, .data = 0 }).label(value);
}

/// Text-only copy action (e.g. a notice card): shows `label`, then "Copied" for `FEEDBACK_MS`.
pub fn action(value: []const u8, label: []const u8) Element {
    const window = elements.active_window();
    const index = window.alloc_slot(ActionSlot, .{ .value = value, .label = label }) orelse
        return .none;
    return elements.widget(.{ .lower = lower_action, .data = index });
}

/// Returns whether the Clipboard at `(parent, src, key)` is currently showing copy feedback.
pub fn is_copied(ctx: *const Context, parent: Id, src: SourceLocation, key: Key) bool {
    const id = id_file.make(parent, src, key);
    const deadline = ctx.peek_state(u64, id, FEEDBACK_SLOT) orelse return false;
    return ctx.now_ms < deadline.*;
}

/// The inner button's ID for callers that inspect `ctx.capture` before drawing.
pub fn button_id(parent: Id, src: SourceLocation, key: Key) Id {
    const id = id_file.make(parent, src, key);
    return id_file.make(id, src, BUTTON_KEY);
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    _ = try draw(ctx, @src(), meta.label, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
        .size = if (meta.control_size_set) meta.control_size else .default,
    });
}

fn lower_action(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(ActionSlot, window.widget_of(node).data).*;
    _ = try draw(ctx, @src(), slot.value, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .look = .action_text,
        .label = slot.label,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
}

/// Requests a clipboard write on activation, in begin/end code. Pass `value = null` when the
/// caller computes the copied text lazily on click and calls `ctx.copy` itself.
pub fn draw(
    ctx: *Context,
    src: SourceLocation,
    value: ?[]const u8,
    options: Options,
) Error!bool {
    const pixel = ctx.metrics.unit == .pixel;
    const grow_h = (options.look == .action_text and pixel) or options.look == .inline_text;
    const id = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = COMPONENT_TAG,
        .height = if (grow_h) .grow else .fit,
        .align_y = .center,
        .gap = if (options.feedback != .replace) options.gap else .none,
    });
    defer ctx.close();
    const deadline = try ctx.state(u64, id, FEEDBACK_SLOT, 0);
    const copied = ctx.now_ms < deadline.*;
    if (copied and options.feedback == .beside_before and options.copied_label.len > 0) {
        _ = try element.label(ctx, src, options.copied_label, .{
            .role = .small,
            .color = options.copied_color,
            .wrap = .none,
        });
    }
    const fired = try draw_button(ctx, src, copied, options);
    if (copied and options.feedback == .beside_after and options.copied_label.len > 0) {
        _ = try element.label(ctx, src, options.copied_label, .{
            .role = .small,
            .color = options.copied_color,
            .wrap = .none,
        });
    }
    if (fired) {
        if (value) |bytes| try ctx.copy(bytes);
        deadline.* = ctx.now_ms +| FEEDBACK_MS;
        ctx.refresh(src);
    }
    if (ctx.now_ms < deadline.*) ctx.wake_at(deadline.*, src);
    return fired;
}

fn draw_button(
    ctx: *Context,
    src: SourceLocation,
    copied: bool,
    options: Options,
) Error!bool {
    const label = if (copied) options.copied_label else options.label;
    const icon: Icon = if (copied) options.copied_icon else options.icon;
    switch (options.look) {
        .control => {
            if (options.show_label and label.len != 0) {
                return Button.draw(ctx, src, label, .{
                    .key = BUTTON_KEY,
                    .tag = options.tag,
                    .size = options.size,
                    .variant = .subtle,
                    .icon = icon,
                    .disabled = options.disabled,
                    .tab = options.tab,
                    .tab_index = options.tab_index,
                });
            }
            const tip = if (copied)
                (options.copied_tooltip orelse options.copied_label)
            else
                (options.tooltip_text orelse options.label);
            return IconButton.button(ctx, src, icon, .{
                .key = BUTTON_KEY,
                .tag = options.tag,
                .size = options.size,
                .accessible_label = label,
                .tooltip_text = tip,
                .tooltip_options = options.tooltip_options,
                .disabled = options.disabled,
                .tab = options.tab,
                .tab_index = options.tab_index,
                .icon_size = options.icon_size,
            });
        },
        .action_text => {
            if (ctx.metrics.unit == .cell) {
                return Button.draw(ctx, src, label, .{
                    .key = BUTTON_KEY,
                    .tag = options.tag,
                    .variant = .subtle,
                    .inset = .wide,
                    .disabled = options.disabled,
                    .tab = options.tab,
                    .tab_index = options.tab_index,
                });
            }
            const btn_id = try ctx.make_id(src, BUTTON_KEY);
            const hit = try element.interact(ctx, src, btn_id, .{
                .tab = if (options.tab) .stop else null,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            });
            try element.box_open(ctx, btn_id, .{
                .tag = options.tag,
                .semantic = .button,
                .accessible_label = label,
                .height = .grow,
                .align_x = .center,
                .align_y = .center,
                .overlay_border = true,
                .border_color = .focus,
                .border = if (hit.ring) .thin else .none,
            });
            _ = try element.label(ctx, src, label, .{
                .color = if (options.disabled)
                    .faint
                else if (hit.hovered) .strong else .accent,
                .wrap = .none,
            });
            ctx.close();
            return hit.fired();
        },
        .inline_text => {
            const btn_id = try ctx.make_id(src, BUTTON_KEY);
            const hit = try element.interact(ctx, src, btn_id, .{
                .tab = if (options.tab) .stop else null,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            });
            try element.box_open(ctx, btn_id, .{
                .tag = options.tag,
                .semantic = .button,
                .accessible_label = label,
                .height = .grow,
                .padding_x = if (ctx.metrics.unit == .pixel) .sm else .none,
                .align_y = .center,
            });
            _ = try element.label(ctx, src, label, .{
                .role = .small,
                .color = if (options.disabled)
                    .faint
                else if (hit.hovered) .text else .faint_text,
                .wrap = .none,
            });
            ctx.close();
            return hit.fired();
        },
        .plain_icon => {
            assert(options.side > 0);
            const btn_id = try ctx.make_id(src, BUTTON_KEY);
            const hit = try element.interact(ctx, src, btn_id, .{
                .tab = if (options.tab) .stop else null,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            });
            try element.box_open(ctx, btn_id, .{
                .tag = options.tag,
                .semantic = .button,
                .accessible_label = label,
                .width = .{ .fixed = options.side },
                .height = .{ .fixed = options.side },
                .align_x = .center,
                .align_y = .center,
            });
            const tip = if (copied)
                (options.copied_tooltip orelse "")
            else
                (options.tooltip_text orelse "");
            if (tip.len > 0) {
                try tooltip_file.Tooltip.new(btn_id).text(tip)
                    .with(options.tooltip_options).show(ctx);
            }
            _ = try element.label(ctx, src, icon.glyph(), .{
                .color = if (options.disabled) .faint else .muted,
                .icon = icon,
                .icon_size = options.icon_size orelse .medium,
                .wrap = .none,
            });
            ctx.close();
            return hit.fired();
        },
    }
}
