//! A copy button with feedback owned by the UI, not the caller.

const std = @import("std");
const Button = @import("kit/button.zig");
const IconButton = @import("kit/icon_button.zig");
const Icon = @import("command.zig").Icon;
const context = @import("context.zig");
const element = @import("element.zig");
const Key = @import("id.zig").Key;
const metrics = @import("metrics.zig");

const FEEDBACK_MS = 1_500;
const FEEDBACK_SLOT = 1;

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

/// Requests a clipboard write on activation. A new copy restarts the feedback time.
pub fn copy_button(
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
    const button_src = @src();
    const fired = if (options.show_label and label.len != 0)
        try Button.draw(ctx, button_src, label, .{
            .tag = options.tag,
            .size = options.size,
            .variant = .subtle,
            .icon = icon,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        })
    else
        try IconButton.button(ctx, button_src, icon, .{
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
