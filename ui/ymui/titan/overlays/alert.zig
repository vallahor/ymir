//! An inline status message. The caller decides whether a close request hides it.
const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const IconButton = @import("../controls/icon_button.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const Key = @import("ymui").id.Key;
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

/// An inline status message, chained: `Alert.new(.warning).title("Low disk").description(..)`,
/// then `show(ctx, @src())`. Only the optional action and close buttons take focus and events.
pub const Alert = struct {
    options: Options = .{},

    pub fn new(value: Tone) Alert {
        return .{ .options = .{ .tone = value } };
    }

    pub fn key(alert: Alert, value: Key) Alert {
        var next = alert;
        next.options.key = value;
        return next;
    }

    pub fn tag(alert: Alert, value: []const u8) Alert {
        var next = alert;
        next.options.tag = value;
        return next;
    }

    pub fn disabled(alert: Alert, value: bool) Alert {
        var next = alert;
        next.options.disabled = value;
        return next;
    }

    pub fn tab_index(alert: Alert, value: u16) Alert {
        var next = alert;
        next.options.tab_index = value;
        return next;
    }

    pub fn tone(alert: Alert, value: Tone) Alert {
        var next = alert;
        next.options.tone = value;
        return next;
    }

    /// The default is the tone's icon; `.none` hides it.
    pub fn icon(alert: Alert, value: command.Icon) Alert {
        var next = alert;
        next.options.icon = value;
        return next;
    }

    pub fn title(alert: Alert, value: []const u8) Alert {
        var next = alert;
        next.options.title = value;
        return next;
    }

    pub fn description(alert: Alert, value: []const u8) Alert {
        var next = alert;
        next.options.description = value;
        return next;
    }

    /// A link button; `Result.action` reports its click.
    pub fn action(alert: Alert, label: []const u8, button_tag: []const u8) Alert {
        var next = alert;
        next.options.action = label;
        next.options.action_tag = button_tag;
        return next;
    }

    /// A close button; `Result.closed` reports its click.
    pub fn dismissable(alert: Alert, close_tag: []const u8) Alert {
        var next = alert;
        next.options.dismissable = true;
        next.options.close_tag = close_tag;
        return next;
    }

    pub fn width(alert: Alert, value: element.Sizing) Alert {
        var next = alert;
        next.options.width = value;
        return next;
    }

    pub fn show(alert: Alert, ctx: *Context, src: SourceLocation) Error!Result {
        return draw(ctx, src, alert.options);
    }
};

const Options = struct {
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

fn draw(ctx: *Context, src: SourceLocation, options: Options) Error!Result {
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
            try element.label(ctx, @src(), options.title, .{
                .role = .bold,
                .color = if (options.tone == .info) .accent_text else tone,
            })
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
            result.action = try Button.draw(ctx, @src(), options.action, .{
                .tag = options.action_tag,
                .variant = .link,
                .size = .compact,
                // The danger ink of the icon and the title is near the accent text.
                .underline = options.tone == .danger,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            });
        }
    }
    if (options.dismissable) result.closed = try IconButton.button(ctx, @src(), .close, .{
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
