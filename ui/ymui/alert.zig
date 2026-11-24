//! An inline status message. The caller decides whether a close request hides it.
const std = @import("std");
const buttons = @import("buttons.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const Key = @import("id.zig").Key;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Tone = enum(u8) {
    info,
    success,
    warning,
    danger,

    pub fn color(tone: Tone) command.ColorToken {
        return switch (tone) {
            .info => .accent,
            .success => .success,
            .warning => .warning,
            .danger => .danger,
        };
    }

    pub fn icon(tone: Tone) command.Icon {
        return switch (tone) {
            .info => .info,
            .success => .circle_check,
            .warning => .triangle_alert,
            .danger => .circle_x,
        };
    }
};

pub const AlertOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    tone: Tone = .info,
    /// Null uses the tone's icon; `.none` hides it.
    icon: ?command.Icon = null,
    title: []const u8 = "",
    description: []const u8 = "",
    action: []const u8 = "",
    action_tag: []const u8 = "",
    dismissable: bool = false,
    close_tag: []const u8 = "",
    width: element.Sizing = .grow,
};

pub const Result = struct { action: bool = false, closed: bool = false };

/// Draws the alert. Only the optional action and close buttons take focus and events.
pub fn alert(ctx: *Context, src: SourceLocation, options: AlertOptions) Error!Result {
    const id = try ctx.make_id(src, options.key);
    const tone = options.tone.color();
    const icon = options.icon orelse options.tone.icon();
    var look = element.resolve(ctx, .card, .md, .{ .disabled = options.disabled });
    look.look.border = tone;
    if (ctx.metrics.unit == .pixel) look.fill_override = tint(ctx, tone);
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .width = options.width,
        .semantic = .status,
        .accessible_label = options.title,
        .padding = .md,
        .gap = .sm,
        .overlay_border = true,
    });
    defer ctx.close();
    const icon_id = if (icon != .none)
        try element.label(ctx, @src(), icon.glyph(), .{
            .icon = icon,
            .color = tone,
            .wrap = .none,
        })
    else
        null;
    var result: Result = .{};
    {
        _ = try element.box_begin(ctx, @src(), .{
            .direction = .column,
            .width = .grow,
            .gap = .sm,
        });
        defer ctx.close();
        const title = if (options.title.len > 0)
            try element.label(ctx, @src(), options.title, .{ .role = .bold, .color = tone })
        else
            null;
        const description = if (options.description.len > 0)
            try element.label(ctx, @src(), options.description, .{ .color = look.text() })
        else
            null;
        if (icon_id) |mark| {
            if (title orelse description) |line| ctx.align_icon_to_label(mark, line);
        }
        if (options.action.len > 0) {
            result.action = try buttons.button(ctx, @src(), options.action, .{
                .tag = options.action_tag,
                .variant = .link,
                .size = .compact,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            });
        }
    }
    if (options.dismissable) result.closed = try buttons.icon_only(ctx, @src(), .close, .{
        .tag = options.close_tag,
        .accessible_label = "Dismiss alert",
        .size = .compact,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    return result;
}

fn tint(ctx: *const Context, tone: command.ColorToken) command.Rgba {
    const surface = ctx.options.theme.rgba(.surface);
    const color = ctx.options.theme.rgba(tone);
    return .{
        .r = tint_channel(surface.r, color.r),
        .g = tint_channel(surface.g, color.g),
        .b = tint_channel(surface.b, color.b),
        .a = surface.a,
    };
}

fn tint_channel(surface: u8, color: u8) u8 {
    return @intCast(@divTrunc(@as(u16, surface) * 7 + color, 8));
}
