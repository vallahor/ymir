//! A single-line notice. The buttons take the full card height; the glyphs do not.
const std = @import("std");
const IconButton = @import("kit/icon_button.zig");
const Button = @import("kit/button.zig");
const command = @import("command.zig");
const component = @import("component.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const Key = @import("id.zig").Key;
const SourceLocation = std.lang.SourceLocation;

pub fn pixels(
    ctx: *const context.Context,
    key: Key,
    border: command.ColorToken,
) element.BoxOptions {
    std.debug.assert(ctx.metrics.unit == .pixel);
    const scale = ctx.metrics.line / 20;
    const available = @max(0, ctx.metrics.size.width - 2 * ctx.metrics.gap(.xl));
    const override = if (border == .success) ctx.options.theme.notice_success_border else null;
    return .{
        .key = key,
        .tag = "toast",
        .width = .{ .fixed = @min(380 * scale, available) },
        .height = .{ .fixed = 36 * scale },
        .padding_x = .lg,
        .gap = .lg,
        .fill = .surface,
        .border = .thin,
        .border_color = border,
        .border_override = override,
        .overlay_border = true,
        .popup_shadow = true,
        .radius = .card,
        .align_y = .center,
    };
}

pub fn message(ctx: *context.Context, src: SourceLocation, value: []const u8) context.Error!void {
    _ = try element.box_begin(ctx, src, .{ .width = .grow, .clip_x = true });
    defer element.box_end(ctx);
    _ = try element.label(ctx, @src(), value, .{ .wrap = .none });
}

pub const Control = union(enum) { close, action: []const u8 };

pub fn button(
    ctx: *context.Context,
    src: SourceLocation,
    control: Control,
    tag: []const u8,
) context.Error!bool {
    if (ctx.metrics.unit == .cell) return switch (control) {
        .close => IconButton.button(ctx, src, .close, .{ .size = .medium, .tag = tag }),
        .action => |label| Button.wide(ctx, src, label, .{ .tag = tag, .variant = .subtle }),
    };
    const id = try ctx.make_id(src, .none);
    const hit = try element.interact(ctx, src, id, .{});
    try element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .accessible_label = switch (control) {
            .close => "Close",
            .action => |label| label,
        },
        .states = hit.states(false, false),
        .width = if (control == .close) .{ .fixed = ctx.metrics.line } else .fit,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
        .border = if (hit.ring) .thin else .none,
        .border_color = .focus,
    });
    defer element.box_end(ctx);
    switch (control) {
        .close => _ = try element.label(ctx, @src(), command.Icon.close.glyph(), .{
            .color = if (hit.hovered) .text else .faint,
            .icon = .close,
            .wrap = .none,
        }),
        .action => |label| _ = try element.label(ctx, @src(), label, .{
            .color = if (hit.hovered) .strong else .accent,
            .wrap = .none,
        }),
    }
    return hit.fired();
}
