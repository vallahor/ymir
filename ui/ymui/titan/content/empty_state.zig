//! What a view with no content shows: an icon, a title, a description and one action.
//! `EmptyState.new("No results").description("Try again.").action("Retry").show(ctx, @src())`
//! returns true when the action fires. `EmptyState.failure("Cannot load runs")` is the error state:
//! a danger icon and a Retry action. A state with a `second_action` calls `pick`, which names the
//! action that fired.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;

const EmptyState = @This();
const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const Source = std.lang.SourceLocation;

pub const Variant = enum(u8) {
    /// Full empty state for a page or panel: centered icon, heading title, description and action.
    default,
    /// Compact empty state for menus and list sections: left-aligned, tight padding, small text.
    compact,
};

options: Options,

const Options = struct {
    title: []const u8,
    key: Key = .none,
    tag: []const u8 = "",
    variant: Variant = .default,
    disabled: bool = false,
    tab_index: u16 = 0,
    icon: ?command.Icon = null,
    icon_color: command.ColorToken = .muted,
    semantic: command.Semantic = .group,
    description: []const u8 = "",
    /// Empty: no action button.
    action: []const u8 = "",
    action_tag: []const u8 = "",
    action_variant: Button.Variant = .secondary,
    /// A quiet way out beside the action, such as "Open on the web". Empty: none.
    second_action: []const u8 = "",
    second_tag: []const u8 = "",
};

pub const Pick = enum { none, action, second };

pub fn new(title: []const u8) EmptyState {
    assert(title.len > 0);
    return .{ .options = .{ .title = title } };
}

/// A view that could not load: put the reason in `description`. The Retry action fires `show`.
pub fn failure(title: []const u8) EmptyState {
    var state = new(title).icon(.circle_alert).action("Retry");
    state.options.icon_color = .danger;
    state.options.semantic = .status;
    return state;
}

pub fn variant(state: EmptyState, value: Variant) EmptyState {
    var next = state;
    next.options.variant = value;
    return next;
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

/// A second, quiet button after the action. Read it with `pick`.
pub fn second_action(state: EmptyState, label: []const u8, second_tag: []const u8) EmptyState {
    assert(label.len > 0);
    var next = state;
    next.options.second_action = label;
    next.options.second_tag = second_tag;
    return next;
}

pub fn action_variant(state: EmptyState, value: Button.Variant) EmptyState {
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
    assert(state.options.second_action.len == 0);
    return try state.pick(ctx, src) == .action;
}

/// Returns the action that fires.
pub fn pick(state: EmptyState, ctx: *Context, src: Source) Error!Pick {
    assert(state.options.second_action.len == 0 or state.options.action.len > 0);
    const options = state.options;
    const is_compact = options.variant == .compact;
    const shown_icon = options.icon orelse switch (options.variant) {
        .default => command.Icon.circle_alert,
        .compact => command.Icon.none,
    };
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = options.semantic,
        .accessible_label = options.title,
        .direction = .column,
        .align_x = if (is_compact) .start else .center,
        .width = .grow,
        .padding = if (is_compact) .sm else .md,
        .gap = if (is_compact) .xs else .sm,
    });
    defer element.box_end(ctx);
    if (is_compact) {
        if (shown_icon != .none) {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .row,
                .align_y = .center,
                .width = .grow,
                .gap = .xs,
            });
            defer element.box_end(ctx);
            _ = try element.label(ctx, @src(), shown_icon.glyph(), .{
                .icon = shown_icon,
                .color = options.icon_color,
                .wrap = .none,
            });
            _ = try element.label(ctx, @src(), options.title, .{
                .role = .small,
                .color = .muted,
            });
        } else {
            _ = try element.label(ctx, @src(), options.title, .{
                .role = .small,
                .color = .muted,
            });
        }
        if (options.description.len > 0) {
            _ = try element.label(ctx, @src(), options.description, .{
                .role = .small,
                .color = .faint_text,
            });
        }
        return draw_actions(ctx, options, .compact);
    }
    if (shown_icon != .none) {
        _ = try element.label(ctx, @src(), shown_icon.glyph(), .{
            .icon = shown_icon,
            .color = options.icon_color,
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, @src(), options.title, .{
        .role = .h3,
        .color = .strong,
        .text_align = .center,
    });
    if (options.description.len > 0) {
        _ = try element.label(ctx, @src(), options.description, .{
            .color = .muted,
            .text_align = .center,
        });
    }
    return draw_actions(ctx, options, .default);
}

fn draw_actions(ctx: *Context, options: Options, size: metrics.ControlSize) Error!Pick {
    if (options.action.len == 0) return .none;
    const both = options.second_action.len > 0;
    if (both) _ = try element.box_begin(ctx, @src(), .{ .align_y = .center, .gap = .sm });
    defer if (both) element.box_end(ctx);
    var picked: Pick = .none;
    if (try Button.draw(ctx, @src(), options.action, .{
        .tag = options.action_tag,
        .variant = options.action_variant,
        .size = size,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    })) picked = .action;
    if (both and try Button.draw(ctx, @src(), options.second_action, .{
        .tag = options.second_tag,
        .variant = .subtle,
        .size = size,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    })) picked = .second;
    return picked;
}
