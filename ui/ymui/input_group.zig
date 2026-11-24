//! A text input with optional addons on either side.

const std = @import("std");
const buttons = @import("buttons.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const ids = @import("id.zig");
const text_input = @import("text_input.zig");

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Addon = union(enum) {
    none,
    text: []const u8,
    icon: command.Icon,
    button: Button,
};

pub const Button = struct {
    face: @import("toggle.zig").Face,
    tag: []const u8 = "",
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
    cleared: bool = false,
};

pub fn input_group(
    ctx: *Context,
    src: SourceLocation,
    buffer: *text_input.TextBuffer,
    options: Options,
) Error!Result {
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
    const prefix_fired = try addon(ctx, @src(), options.prefix, input.disabled, input.tab_index);
    const escape = search and !input.disabled and buffer.len > 0 and
        (input.focus orelse (ctx.focus == input_id)) and take_escape(ctx, src);
    var result: Result = .{
        .input = try text_input.text_input(ctx, input_src, buffer, input),
        .prefix_fired = prefix_fired,
    };
    result.suffix_fired = try addon(
        ctx,
        @src(),
        options.suffix,
        input.disabled or (search and buffer.len == 0),
        input.tab_index,
    );
    if (search and (escape or result.suffix_fired) and buffer.len > 0) {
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

fn addon(
    ctx: *Context,
    src: SourceLocation,
    face: Addon,
    disabled: bool,
    tab_index: u16,
) Error!bool {
    const color: command.ColorToken = if (disabled) .faint else .muted;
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
        .button => |button| return switch (button.face) {
            .text => |text| buttons.button(ctx, src, text, .{
                .tag = button.tag,
                .size = .compact,
                .disabled = disabled or button.disabled,
                .tab_index = tab_index,
            }),
            .icon => |icon| buttons.icon_only(ctx, src, icon.glyph, .{
                .tag = button.tag,
                .size = .compact,
                .accessible_label = icon.label,
                .disabled = disabled or button.disabled,
                .tab_index = tab_index,
            }),
        },
    }
    return false;
}
