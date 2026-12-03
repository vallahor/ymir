//! What a view with no content shows: an icon, a title, a description and one action.
//! `EmptyState.new("No results").description("Try again.").action("Retry").show(ctx, @src())`
//! returns true when the action fires.

const std = @import("std");
const buttons = @import("../buttons.zig");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const id_file = @import("../id.zig");

const EmptyState = @This();
const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const Source = std.lang.SourceLocation;

options: Options,

const Options = struct {
    title: []const u8,
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    icon: command.Icon = .circle_alert,
    description: []const u8 = "",
    /// Empty: no action button.
    action: []const u8 = "",
    action_tag: []const u8 = "",
    action_variant: buttons.Variant = .secondary,
};

pub fn new(title: []const u8) EmptyState {
    assert(title.len > 0);
    return .{ .options = .{ .title = title } };
}

pub fn key(state: EmptyState, value: Key) EmptyState {
    var next = state;
    next.options.key = value;
    return next;
}

pub fn tag(state: EmptyState, value: []const u8) EmptyState {
    var next = state;
    next.options.tag = value;
    return next;
}

/// `.none` shows no icon.
pub fn icon(state: EmptyState, value: command.Icon) EmptyState {
    var next = state;
    next.options.icon = value;
    return next;
}

pub fn description(state: EmptyState, value: []const u8) EmptyState {
    var next = state;
    next.options.description = value;
    return next;
}

/// The label of the action button.
pub fn action(state: EmptyState, label: []const u8) EmptyState {
    assert(label.len > 0);
    var next = state;
    next.options.action = label;
    return next;
}

pub fn action_tag(state: EmptyState, value: []const u8) EmptyState {
    var next = state;
    next.options.action_tag = value;
    return next;
}

pub fn action_variant(state: EmptyState, value: buttons.Variant) EmptyState {
    var next = state;
    next.options.action_variant = value;
    return next;
}

/// The action takes no input and draws muted.
pub fn disabled(state: EmptyState, value: bool) EmptyState {
    var next = state;
    next.options.disabled = value;
    return next;
}

pub fn tab_index(state: EmptyState, value: u16) EmptyState {
    var next = state;
    next.options.tab_index = value;
    return next;
}

/// Returns true when the action fires.
pub fn show(state: EmptyState, ctx: *Context, src: Source) Error!bool {
    const options = state.options;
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
    defer element.box_end(ctx);
    if (options.icon != .none) {
        _ = try element.label(ctx, @src(), options.icon.glyph(), .{
            .icon = options.icon,
            .color = .muted,
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, @src(), options.title, .{ .role = .h3, .color = .strong });
    if (options.description.len > 0) {
        _ = try element.label(ctx, @src(), options.description, .{ .color = .muted });
    }
    if (options.action.len == 0) return false;
    return buttons.button(ctx, @src(), options.action, .{
        .tag = options.action_tag,
        .variant = options.action_variant,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
}
