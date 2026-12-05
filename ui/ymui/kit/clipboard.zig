//! Clipboard: a copy button with feedback owned by the UI, not the caller. A click, Enter or
//! Space copies the value and shows the check for a while. `Clipboard.new(path).tag("copy")`:
//! the element copies its label text.

const std = @import("std");
const Button = @import("button.zig");
const IconButton = @import("icon_button.zig");
const Icon = @import("../command.zig").Icon;
const context = @import("../context.zig");
const element = @import("../element.zig");
const id_file = @import("../id.zig");
const Key = id_file.Key;
const metrics = @import("../metrics.zig");
const elements = @import("../elements.zig");

pub const FEEDBACK_MS = 1_500;
const FEEDBACK_SLOT = 1;
const BUTTON_KEY: Key = .{ .number = 1 };

pub const Status = struct {
    copied: bool = false,
    held: bool = false,
    focused: bool = false,
    deadline: u64 = 0,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: metrics.ControlSize = .compact,
    /// Show the label beside the icon, instead of using it only for the tooltip.
    show_label: bool = false,
    label: []const u8 = "Copy",
    copied_label: []const u8 = "Copied",
};

/// `value` is the text to copy.
pub fn new(value: []const u8) elements.Element {
    return elements.widget(.{ .lower = lower, .data = 0 }).label(value);
}

fn lower(
    ctx: *context.Context,
    window: *elements.Window,
    _: @import("../id.zig").Id,
    node: elements.Element,
) context.Error!void {
    const meta = window.meta_of(node);
    _ = try draw(ctx, @src(), meta.label, .{
        .tag = meta.tag,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
        .size = if (meta.control_size_set) meta.control_size else .compact,
    });
}

/// Reads feedback, pointer capture and focus for a hover-only `draw` under `parent`.
pub fn status(
    ctx: *context.Context,
    parent: id_file.Id,
    src: std.lang.SourceLocation,
    key: Key,
) context.Error!Status {
    const box_id = id_file.make(parent, src, key);
    const btn_id = id_file.make(box_id, src, BUTTON_KEY);
    const deadline = try ctx.state(u64, box_id, FEEDBACK_SLOT, 0);
    return .{
        .copied = ctx.now_ms < deadline.*,
        .held = ctx.capture != .none and ctx.capture == btn_id,
        .focused = ctx.tabs.visible and ctx.focus != .none and ctx.focus == btn_id,
        .deadline = deadline.*,
    };
}

/// Requests a clipboard write on activation, in begin/end code. A new copy restarts the timer.
pub fn draw(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    value: []const u8,
    options: Options,
) context.Error!bool {
    const id = try element.box_begin(ctx, src, .{ .key = options.key });
    defer ctx.close();
    const deadline = try ctx.state(u64, id, FEEDBACK_SLOT, 0);
    const copied = ctx.now_ms < deadline.*;
    const label = if (copied) options.copied_label else options.label;
    const icon: Icon = if (copied) .check else .copy;
    const fired = if (options.show_label and label.len != 0)
        try Button.draw(ctx, src, label, .{
            .key = BUTTON_KEY,
            .tag = options.tag,
            .size = options.size,
            .variant = .subtle,
            .icon = icon,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        })
    else
        try IconButton.button(ctx, src, icon, .{
            .key = BUTTON_KEY,
            .tag = options.tag,
            .size = options.size,
            .accessible_label = label,
            .tooltip_text = label,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        });
    if (fired) {
        try ctx.copy(value);
        deadline.* = ctx.now_ms +| FEEDBACK_MS;
        ctx.refresh(src);
    }
    if (ctx.now_ms < deadline.*) ctx.wake_at(deadline.*, src);
    return fired;
}
