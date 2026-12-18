//! A fixed-height status bar. The side regions share the space around the center.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const component = @import("ymui").component;
const context = @import("ymui").context;
const element = @import("ymui").element;
const command = @import("ymui").command;
const Key = @import("ymui").id.Key;

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Region = enum(u8) { left, center, right };

pub const StatusBarOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
};

pub const Frame = struct { disabled: bool, tab_index: u16 };

/// Open the bar, then add the left, center and right regions in order. Open empty side slots
/// too, so the center has an equal share of the remaining space on either side.
pub fn status_bar_begin(
    ctx: *Context,
    src: SourceLocation,
    options: StatusBarOptions,
) Error!Frame {
    const pad: f32 = @floatFromInt(ctx.metrics.space(.xs));
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = options.width,
        .height = .{ .fixed = ctx.metrics.line + 2 * pad },
        .padding_x = .sm,
        .padding_y = .xs,
        .gap = .sm,
        .fill = .surface,
        .clip_x = true,
        .clip_y = true,
        .align_y = .center,
        .semantic = .group,
    });
    return .{ .disabled = options.disabled, .tab_index = options.tab_index };
}

pub const status_bar_end = element.box_end;

pub const SlotOptions = struct { key: Key = .none, tag: []const u8 = "" };

pub fn status_region_begin(
    ctx: *Context,
    src: SourceLocation,
    region: Region,
    options: SlotOptions,
) Error!void {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = if (region == .center) .fit else .grow,
        .height = .grow,
        .gap = .sm,
        .align_x = switch (region) {
            .left => .start,
            .center => .center,
            .right => .end,
        },
        .align_y = .center,
        .clip_x = region != .center,
    });
}

pub const status_region_end = element.box_end;

pub const LabelOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    color: command.ColorToken = .muted,
};

pub fn status_label(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    options: LabelOptions,
) Error!void {
    _ = try element.label(ctx, src, text, .{
        .key = options.key,
        .tag = options.tag,
        .role = .small,
        .color = options.color,
        .wrap = .none,
    });
}

pub const ButtonOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: ?u16 = null,
    icon: command.Icon = .none,
};

pub fn status_button(
    ctx: *Context,
    src: SourceLocation,
    frame: Frame,
    label: []const u8,
    options: ButtonOptions,
) Error!bool {
    return Button.draw(ctx, src, label, .{
        .key = options.key,
        .tag = options.tag,
        .variant = .subtle,
        .size = .compact,
        .icon = options.icon,
        .disabled = frame.disabled or options.disabled,
        .tab_index = options.tab_index orelse frame.tab_index,
    });
}

pub fn status_separator(ctx: *Context, src: SourceLocation, key: Key) Error!void {
    try component.divider(ctx, src, .{ .key = key, .orientation = .vertical });
}
