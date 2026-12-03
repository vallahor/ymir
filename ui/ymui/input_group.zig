//! A text input with optional addons on either side.

const std = @import("std");
const IconButton = @import("kit/icon_button.zig");
const button_kit = @import("kit/button.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const ids = @import("id.zig");
const text_input = @import("text_input.zig");

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const ADDONS_MAX = 8;
pub const Activations = std.bit_set.Static(ADDONS_MAX);

pub const Addon = union(enum) {
    none,
    text: []const u8,
    icon: command.Icon,
    button: Button,
    /// Draw in this add-on's scope and report whether it performed an action.
    custom: *const fn (*Context, AddonState) Error!bool,
};

pub const AddonState = struct {
    anchor: ids.Id,
    disabled: bool,
    tab_index: u16,
    /// The value at draw time. A suffix sees the edits from this frame.
    value: []const u8,
};

pub const Button = struct {
    face: @import("toggle.zig").Face,
    tag: []const u8 = "",
    size: @import("metrics.zig").ControlSize = .compact,
    variant: ?button_kit.Variant = null,
    disabled: bool = false,
};

pub const Options = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    input: text_input.InputOptions = .{},
    prefix: Addon = .none,
    suffix: Addon = .none,
    /// Extra add-ons follow the legacy slot on each side, in slice order.
    prefixes: []const Addon = &.{},
    suffixes: []const Addon = &.{},
};

pub const SearchOptions = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    input: text_input.InputOptions = .{ .placeholder = "Search" },
    clear_tag: []const u8 = "",
    clear_label: []const u8 = "Clear search",
};

pub const Result = struct {
    input: text_input.InputResult,
    prefix_fired: bool = false,
    suffix_fired: bool = false,
    /// Set bits refer to positions in `prefixes` and `suffixes`, not legacy slots.
    prefix_actions: Activations = .empty,
    suffix_actions: Activations = .empty,
    cleared: bool = false,
};

pub fn input_group(
    ctx: *Context,
    src: SourceLocation,
    buffer: *text_input.TextBuffer,
    options: Options,
) Error!Result {
    if (options.prefixes.len > ADDONS_MAX) return error.ElementsFull;
    if (options.suffixes.len > ADDONS_MAX) return error.ElementsFull;
    return draw(ctx, src, buffer, options, false);
}

/// The clear button and an unmodified Escape in the input clear the query.
/// Escape belongs to the IME while it composes. Clearing returns focus to the input.
pub fn search_input(
    ctx: *Context,
    src: SourceLocation,
    buffer: *text_input.TextBuffer,
    options: SearchOptions,
) Error!Result {
    std.debug.assert(!options.input.multiline);
    return draw(ctx, src, buffer, .{
        .key = options.key,
        .tag = options.tag,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .width = options.width,
        .input = options.input,
        .prefix = .{ .icon = .search },
        .suffix = .{ .button = .{
            .face = .{ .icon = .{ .glyph = .close, .label = options.clear_label } },
            .tag = options.clear_tag,
        } },
    }, true);
}

fn draw(
    ctx: *Context,
    src: SourceLocation,
    buffer: *text_input.TextBuffer,
    options: Options,
    search: bool,
) Error!Result {
    const group_id = try ctx.make_id(src, options.key);
    var input = options.input;
    input.disabled = input.disabled or options.disabled;
    if (options.tab_index != 0) input.tab_index = options.tab_index;
    const input_src = @src();
    // Predict the child ID without registering it. The input registers its own ID.
    const input_id = ids.make(group_id, input_src, input.key);
    var box: element.BoxOptions = .{
        .tag = options.tag,
        .semantic = .group,
        .width = options.width,
        .gap = .xs,
        .align_y = .center,
    };
    if (search) {
        box.padding_x = .md;
        box.padding_y = .sm;
        box.gap = .text_pad; // One gap on either side of the editable text.
        box.overlay_border = true;
        const look = element.resolve(ctx, .input, .xs, .{
            .disabled = input.disabled,
            .focus = !input.disabled and (input.focus orelse (ctx.focus == input_id)),
            .invalid = input.invalid,
        });
        try element.styled_open(ctx, group_id, look, box);
        input.embedded = true;
        input.embedded_padding = .none;
    } else {
        try element.box_open(ctx, group_id, box);
    }
    defer ctx.close();
    var state: AddonState = .{
        .anchor = group_id,
        .disabled = input.disabled,
        .tab_index = input.tab_index,
        .value = buffer.text(),
    };
    const prefix_fired = try addon(ctx, @src(), options.prefix, state);
    const prefix_actions = try addons(ctx, @src(), options.prefixes, state);
    const can_clear = search and !input.disabled and !input.read_only;
    const escape = can_clear and buffer.len > 0 and
        (input.focus orelse (ctx.focus == input_id)) and take_escape(ctx, src);
    var result: Result = .{
        .input = try text_input.text_input(ctx, input_src, buffer, input),
        .prefix_fired = prefix_fired,
        .prefix_actions = prefix_actions,
    };
    state.value = buffer.text();
    if (search) state.disabled = !can_clear or buffer.len == 0;
    result.suffix_fired = try addon(ctx, @src(), options.suffix, state);
    result.suffix_actions = try addons(ctx, @src(), options.suffixes, state);
    if (can_clear and (escape or result.suffix_fired) and buffer.len > 0) {
        try clear(ctx, src, buffer, input, &result);
    }
    return result;
}

fn take_escape(ctx: *Context, src: SourceLocation) bool {
    if (ctx.composing_at_begin or ctx.composition()[0].len != 0) return false;
    const events = ctx.frame_events();
    std.debug.assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled or event.data != .key) continue;
        const key = event.data.key;
        if (key.code != .escape or !key.mods.is_none()) continue;
        ctx.handle(event, src);
        return true;
    }
    return false;
}

fn clear(
    ctx: *Context,
    src: SourceLocation,
    buffer: *text_input.TextBuffer,
    options: text_input.InputOptions,
    result: *Result,
) Error!void {
    if (result.input.focused) {
        try result.input.apply(ctx, buffer, options, .clear);
    } else {
        buffer.set("") catch unreachable; // An empty query fits any buffer.
        result.input.caret = 0;
        result.input.anchor = 0;
        result.input.changed = true;
        result.input.prefix_since = @intCast(ctx.frame_events().len);
    }
    result.cleared = true;
    ctx.focus = result.input.id;
    result.input.focused = true;
    ctx.refresh(src);
}

fn addons(
    ctx: *Context,
    src: SourceLocation,
    faces: []const Addon,
    state: AddonState,
) Error!Activations {
    std.debug.assert(faces.len <= ADDONS_MAX);
    var result: Activations = .empty;
    for (faces, 0..) |face, index| {
        if (face == .none) continue;
        var child = state;
        child.anchor = try element.box_begin(ctx, src, .{
            .key = .{ .number = index },
            .align_y = .center,
        });
        defer element.box_end(ctx);
        if (try addon(ctx, @src(), face, child)) result.set(index);
    }
    return result;
}

fn addon(ctx: *Context, src: SourceLocation, face: Addon, state: AddonState) Error!bool {
    const color: command.ColorToken = if (state.disabled) .faint else .muted;
    switch (face) {
        .none => {},
        .text => |text| _ = try element.label(ctx, src, text, .{ .color = color, .wrap = .none }),
        .icon => |icon| {
            std.debug.assert(icon != .none);
            _ = try element.label(ctx, src, icon.glyph(), .{
                .icon = icon,
                .color = color,
                .wrap = .none,
            });
        },
        .custom => |draw_child| {
            const fired = try draw_child(ctx, state);
            return !state.disabled and fired;
        },
        .button => |button| return switch (button.face) {
            .text => |text| button_kit.draw(ctx, src, text, .{
                .tag = button.tag,
                .size = button.size,
                .variant = button.variant orelse .secondary,
                .disabled = state.disabled or button.disabled,
                .tab_index = state.tab_index,
            }),
            .icon => |icon| IconButton.button(ctx, src, icon.glyph, .{
                .tag = button.tag,
                .size = button.size,
                .variant = button.variant orelse .icon,
                .accessible_label = icon.label,
                .disabled = state.disabled or button.disabled,
                .tab_index = state.tab_index,
            }),
        },
    }
    return false;
}
