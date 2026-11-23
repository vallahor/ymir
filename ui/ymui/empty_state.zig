//! An explanation and optional action for a view with no content.

const std = @import("std");
const buttons = @import("buttons.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const Key = @import("id.zig").Key;

pub const Action = struct {
    label: []const u8,
    tag: []const u8 = "",
    variant: buttons.Variant = .secondary,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    icon: command.Icon = .circle_alert,
    description: []const u8 = "",
    action: ?Action = null,
};

/// Returns true when the optional action fires.
pub fn empty_state(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    title: []const u8,
    options: Options,
) context.Error!bool {
    std.debug.assert(title.len > 0);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .direction = .column,
        .align_x = .center,
        .width = .grow,
        .padding = .md,
        .gap = .sm,
    });
    defer ctx.close();
    if (options.icon != .none) {
        _ = try element.label(ctx, @src(), options.icon.glyph(), .{
            .icon = options.icon,
            .color = .muted,
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, @src(), title, .{ .role = .h3, .color = .strong });
    if (options.description.len > 0) {
        _ = try element.label(ctx, @src(), options.description, .{ .color = .muted });
    }
    const action = options.action orelse return false;
    return buttons.button(ctx, @src(), action.label, .{
        .tag = action.tag,
        .variant = action.variant,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
}
