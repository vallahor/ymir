//! A title strip with caller content, a status slot, and optional window action buttons.
//! The kit reports actions only. The host owns the window and its state.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const IconButton = @import("../controls/icon_button.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const command = @import("ymui").command;
const Key = @import("ymui").id.Key;

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const CRUMBS_MAX = 24;
pub const Controls = enum(u8) { hidden, normal, maximized };
pub const Action = enum(u8) { none, minimize, maximize, close };
pub const Slot = enum(u8) { content, status };

pub const TitleBarOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    controls: Controls = .hidden,
};

pub const Frame = struct { disabled: bool, tab_index: u16, controls: Controls };

/// Opens the title row. Add the content and optional status slots, then call `title_bar_end`.
pub fn title_bar_begin(ctx: *Context, src: SourceLocation, options: TitleBarOptions) Error!Frame {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.control_height(.large) },
        .align_y = .center,
        .padding_x = .sm,
        .gap = .sm,
        .fill = .surface,
        .clip_x = true,
        .semantic = .group,
    });
    return .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .controls = options.controls,
    };
}

pub const SlotOptions = struct { key: Key = .none, tag: []const u8 = "" };

pub fn title_slot_begin(
    ctx: *Context,
    src: SourceLocation,
    slot: Slot,
    options: SlotOptions,
) Error!void {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = if (slot == .content) .grow else .fit,
        .height = .grow,
        .align_y = .center,
        .clip_x = slot == .content,
        .gap = .sm,
    });
}

pub const title_slot_end = element.box_end;

pub const Crumb = struct {
    label: []const u8,
    tag: []const u8 = "",
    /// Show as text (usually the current location) rather than as a link.
    current: bool = false,
    disabled: bool = false,
};

/// Draws a path inside the content slot. Returns the index of the last link activated, if any.
pub fn breadcrumbs(
    ctx: *Context,
    src: SourceLocation,
    frame: Frame,
    crumbs: []const Crumb,
    options: SlotOptions,
) Error!?u32 {
    std.debug.assert(crumbs.len <= CRUMBS_MAX);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = "Breadcrumbs",
        .align_y = .center,
        .gap = .xs,
    });
    defer ctx.close();
    var result: ?u32 = null;
    for (crumbs, 0..) |crumb, index| {
        const key: Key = .{ .number = index };
        if (index != 0) {
            const icon: command.Icon = .chevron_right;
            _ = try element.label(ctx, @src(), icon.glyph(), .{
                .key = key,
                .icon = icon,
                .icon_size = .small,
                .color = .muted,
                .wrap = .none,
            });
        }
        if (crumb.current) {
            _ = try element.label(ctx, @src(), crumb.label, .{
                .key = key,
                .tag = crumb.tag,
                .color = .strong,
                .wrap = .none,
            });
        } else if (try Button.draw(ctx, @src(), crumb.label, .{
            .key = key,
            .tag = crumb.tag,
            .variant = .link,
            .size = .compact,
            .disabled = frame.disabled or crumb.disabled,
            .tab_index = frame.tab_index,
        })) result = @intCast(index);
    }
    return result;
}

/// Finishes the title bar. In maximized mode `.maximize` requests that the host restore it.
pub fn title_bar_end(ctx: *Context, src: SourceLocation, frame: Frame) Error!Action {
    defer ctx.close();
    if (frame.controls == .hidden) return .none;
    _ = try element.box_begin(ctx, src, .{ .align_y = .center, .gap = .xs });
    defer ctx.close();
    var result: Action = .none;
    const maximized = frame.controls == .maximized;
    const controls = [_]struct { action: Action, icon: command.Icon, label: []const u8 }{
        .{ .action = .minimize, .icon = .collapse_all, .label = "Minimize" },
        .{
            .action = .maximize,
            .icon = if (maximized) .copy else .square,
            .label = if (maximized) "Restore" else "Maximize",
        },
        .{ .action = .close, .icon = .close, .label = "Close" },
    };
    for (controls) |control| {
        if (try IconButton.button(ctx, @src(), control.icon, .{
            .key = .{ .number = @backingInt(control.action) },
            .size = .compact,
            .accessible_label = control.label,
            .tooltip_text = control.label,
            .disabled = frame.disabled,
            .tab_index = frame.tab_index,
        })) result = control.action;
    }
    return result;
}
