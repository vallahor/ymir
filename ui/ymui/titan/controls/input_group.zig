//! A text input with optional addons on either side:
//! `InputGroup.new(key).value(&buffer).prefix(.{ .text = "$" }).show(ctx, @src())`.
//! `.search()` makes a search field: a search icon, a clear button, and Escape clears.

const InputGroup = @This();

const std = @import("std");
const IconButton = @import("icon_button.zig");
const button_kit = @import("kit_button.zig");
const TextField = @import("text_field.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const ids = @import("ymui").id;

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
    face: @import("toggle_widget.zig").Face,
    tag: []const u8 = "",
    size: @import("ymui").metrics.ControlSize = .compact,
    variant: ?button_kit.Variant = null,
    disabled: bool = false,
};

key: ids.Key = .none,
/// The text; `show` needs it. It lives for the frame that draws the group.
target: ?*TextField.TextBuffer = null,
look: Look = .{},
searching: bool = false,
clear_button: Clear = .{},

const Look = struct {
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    /// The input; its buffer is the group's `value`.
    input: TextField = .{},
    prefix: Addon = .none,
    suffix: Addon = .none,
    /// Extra add-ons follow the legacy slot on each side, in slice order.
    prefixes: []const Addon = &.{},
    suffixes: []const Addon = &.{},
};

/// The clear button of a search field.
const Clear = struct {
    tag: []const u8 = "",
    label: []const u8 = "Clear search",
};

pub const Result = struct {
    input: TextField.Result,
    prefix_fired: bool = false,
    suffix_fired: bool = false,
    /// Set bits refer to positions in `prefixes` and `suffixes`, not legacy slots.
    prefix_actions: Activations = .empty,
    suffix_actions: Activations = .empty,
    cleared: bool = false,
};

pub fn new(key: ids.Key) InputGroup {
    return .{ .key = key };
}

pub fn value(group: InputGroup, buffer: *TextField.TextBuffer) InputGroup {
    var next = group;
    next.target = buffer;
    return next;
}

pub fn tag(group: InputGroup, name: []const u8) InputGroup {
    var next = group;
    next.look.tag = name;
    return next;
}

/// Disables the input and every add-on.
pub fn disabled(group: InputGroup, flag: bool) InputGroup {
    var next = group;
    next.look.disabled = flag;
    return next;
}

/// A nonzero index replaces the tab index of the input.
pub fn tab_index(group: InputGroup, index: u16) InputGroup {
    var next = group;
    next.look.tab_index = index;
    return next;
}

pub fn width(group: InputGroup, sizing: element.Sizing) InputGroup {
    var next = group;
    next.look.width = sizing;
    return next;
}

pub fn input(group: InputGroup, field: TextField) InputGroup {
    var next = group;
    next.look.input = field;
    return next;
}

pub fn prefix(group: InputGroup, face: Addon) InputGroup {
    var next = group;
    next.look.prefix = face;
    return next;
}

pub fn suffix(group: InputGroup, face: Addon) InputGroup {
    var next = group;
    next.look.suffix = face;
    return next;
}

/// Add-ons after the `prefix` slot, in slice order: at most `ADDONS_MAX`.
pub fn prefixes(group: InputGroup, faces: []const Addon) InputGroup {
    var next = group;
    next.look.prefixes = faces;
    return next;
}

/// Add-ons after the `suffix` slot, in slice order: at most `ADDONS_MAX`.
pub fn suffixes(group: InputGroup, faces: []const Addon) InputGroup {
    var next = group;
    next.look.suffixes = faces;
    return next;
}

/// A search field: a search icon before the input and a clear button after it, in place of
/// the add-ons. The clear button and an unmodified Escape in the input clear the query.
/// Escape belongs to the IME while it composes. Clearing returns focus to the input.
pub fn search(group: InputGroup) InputGroup {
    var next = group;
    next.searching = true;
    return next;
}

pub fn clear_tag(group: InputGroup, name: []const u8) InputGroup {
    var next = group;
    next.clear_button.tag = name;
    return next;
}

/// The accessible label of the clear button.
pub fn clear_label(group: InputGroup, text: []const u8) InputGroup {
    var next = group;
    next.clear_button.label = text;
    return next;
}

pub fn show(group: InputGroup, ctx: *Context, src: SourceLocation) Error!Result {
    const buffer = group.target orelse unreachable; // `value` sets the target.
    var options = group.look;
    if (!group.searching) {
        if (options.prefixes.len > ADDONS_MAX) return error.ElementsFull;
        if (options.suffixes.len > ADDONS_MAX) return error.ElementsFull;
        return draw(ctx, src, group.key, buffer, options, false);
    }
    std.debug.assert(!options.input.look.multiline);
    if (options.input.look.placeholder.len == 0) options.input.look.placeholder = "Search";
    options.prefix = .{ .icon = .search };
    options.suffix = .{ .button = .{
        .face = .{ .icon = .{ .glyph = .close, .label = group.clear_button.label } },
        .tag = group.clear_button.tag,
    } };
    options.prefixes = &.{};
    options.suffixes = &.{};
    return draw(ctx, src, group.key, buffer, options, true);
}

fn draw(
    ctx: *Context,
    src: SourceLocation,
    key: ids.Key,
    buffer: *TextField.TextBuffer,
    options: Look,
    searching: bool,
) Error!Result {
    const group_id = try ctx.make_id(src, key);
    var entry = options.input.look;
    entry.disabled = entry.disabled or options.disabled;
    if (options.tab_index != 0) entry.tab_index = options.tab_index;
    const input_src = @src();
    // Predict the child ID without registering it. The input registers its own ID.
    const input_id = ids.make(group_id, input_src, entry.key);
    var box: element.BoxOptions = .{
        .tag = options.tag,
        .semantic = .group,
        .width = options.width,
        .gap = .xs,
        .align_y = .center,
    };
    if (searching) {
        box.padding_x = .md;
        box.padding_y = .sm;
        box.gap = .text_pad; // One gap on either side of the editable text.
        box.overlay_border = true;
        const look = element.resolve(ctx, .input, .xs, .{
            .disabled = entry.disabled,
            .focus = !entry.disabled and (entry.focus orelse (ctx.focus == input_id)),
            .invalid = entry.invalid,
        });
        try element.styled_open(ctx, group_id, look, box);
        entry.embedded = true;
        entry.embedded_padding = .none;
    } else {
        try element.box_open(ctx, group_id, box);
    }
    defer ctx.close();
    var state: AddonState = .{
        .anchor = group_id,
        .disabled = entry.disabled,
        .tab_index = entry.tab_index,
        .value = buffer.text(),
    };
    const prefix_fired = try addon(ctx, @src(), options.prefix, state);
    const prefix_actions = try addons(ctx, @src(), options.prefixes, state);
    const can_clear = searching and !entry.disabled and !entry.read_only;
    const escape = can_clear and buffer.len > 0 and
        (entry.focus orelse (ctx.focus == input_id)) and take_escape(ctx, src);
    var result: Result = .{
        .input = try with_look(options.input, buffer, entry).show(ctx, input_src),
        .prefix_fired = prefix_fired,
        .prefix_actions = prefix_actions,
    };
    state.value = buffer.text();
    if (searching) state.disabled = !can_clear or buffer.len == 0;
    result.suffix_fired = try addon(ctx, @src(), options.suffix, state);
    result.suffix_actions = try addons(ctx, @src(), options.suffixes, state);
    if (can_clear and (escape or result.suffix_fired) and buffer.len > 0) {
        try clear(ctx, src, with_look(options.input, buffer, entry), &result);
    }
    return result;
}

/// The group's input over `buffer` with the look that the group resolved.
fn with_look(
    field: TextField,
    buffer: *TextField.TextBuffer,
    look: TextField.FieldOptions,
) TextField {
    var resolved = field.value(buffer);
    resolved.look = look;
    return resolved;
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
    field: TextField,
    result: *Result,
) Error!void {
    const buffer = field.target orelse unreachable; // `with_look` sets the target.
    if (result.input.focused) {
        try result.input.apply(ctx, buffer, field.look, .clear);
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
