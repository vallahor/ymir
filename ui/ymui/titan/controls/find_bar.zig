//! The find bar of a view: the query field, the place among the matches, previous, next and
//! close. Enter goes to the next match, Shift+Enter to the previous one, Escape closes from each
//! part. The view owns the search: it reads `changed` and `action`.
//! `const find = try FindBar.show(ctx, @src(), &query, .{ .matches = .{ .at = 2, .total = 9 } });`

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const IconButton = @import("icon_button.zig");
const TextField = @import("text_field.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Matches = struct {
    /// The match in view, from 1; 0 while none is in view.
    at: u32 = 0,
    total: u32 = 0,
    /// The search stopped at its limit: the total shows as "1000+".
    capped: bool = false,
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    /// The tags of the parts, for tests.
    input_tag: []const u8 = "",
    count_tag: []const u8 = "",
    previous_tag: []const u8 = "",
    next_tag: []const u8 = "",
    close_tag: []const u8 = "",
    /// The accessible name of the field, and its placeholder.
    label: []const u8 = "Find",
    /// Null while the search runs, or when the view does not count.
    matches: ?Matches = null,
    /// True takes the focus in this frame: set it when the bar opens.
    focus: ?bool = null,
    width: element.Sizing = .grow,
    tab_index: u16 = 0,
};

pub const Action = enum(u8) { none, previous, next, close };

pub const Response = struct {
    /// The query changed in this frame. It can come with an action: search first, then act on
    /// the new matches.
    changed: bool,
    action: Action,
    input: TextField.Result,
};

/// The bytes of "4294967295 of 4294967295+".
const COUNT_BYTES_MAX = 25;

pub fn show(
    ctx: *Context,
    src: SourceLocation,
    query: *TextField.TextBuffer,
    options: Options,
) Error!Response {
    const bar = try ctx.make_id(src, options.key);
    try element.box_open(ctx, bar, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.label,
        .width = options.width,
        .align_y = .center,
        .padding = .sm,
        .gap = .sm,
        .fill = .raised,
        .radius = .group,
    });
    defer ctx.close();
    const input_src = @src();
    const previous_src = @src();
    const next_src = @src();
    const close_src = @src();
    const empty = if (options.matches) |matches| matches.total == 0 else query.len == 0;
    var action: Action = .none;
    if (ctx.focus == id_file.make(bar, input_src, .none)) {
        action = take_key(ctx, src, .field);
    } else for ([_]SourceLocation{ previous_src, next_src, close_src }) |button_src| {
        if (ctx.focus == id_file.make(bar, button_src, .none))
            action = take_key(ctx, src, .button);
    }
    var field = TextField.new(.none).value(query);
    field.look.tag = options.input_tag;
    field.look.accessible_label = options.label;
    field.look.placeholder = options.label;
    // The bar opens with the focus in the field.
    field.look.placeholder_focused = true;
    field.look.focus = options.focus;
    field.look.tab_index = options.tab_index;
    const input = try field.show(ctx, input_src);
    // The matches are those of the old query: after a change in this frame, only the view knows.
    const none = if (input.changed) query.len == 0 else empty;
    if (none and (action == .previous or action == .next)) action = .none;
    if (options.matches) |matches| {
        if (query.len > 0) try count(ctx, matches, options.count_tag);
    }
    const stop = options.tab_index;
    const previous_tag = options.previous_tag;
    if (try button(ctx, previous_src, .chevron_up, "Previous match", previous_tag, empty, stop))
        action = .previous;
    if (try button(ctx, next_src, .chevron_down, "Next match", options.next_tag, empty, stop))
        action = .next;
    if (try button(ctx, close_src, .close, "Close find", options.close_tag, false, stop))
        action = .close;
    return .{ .changed = input.changed, .action = action, .input = input };
}

fn button(
    ctx: *Context,
    src: SourceLocation,
    icon: command.Icon,
    name: []const u8,
    tag: []const u8,
    disabled: bool,
    tab_index: u16,
) Error!bool {
    return IconButton.button(ctx, src, icon, .{
        .tag = tag,
        .tooltip_text = name,
        .disabled = disabled,
        .tab_index = tab_index,
    });
}

fn count(ctx: *Context, matches: Matches, tag: []const u8) Error!void {
    assert(matches.at <= matches.total);
    var bytes: [COUNT_BYTES_MAX]u8 = undefined;
    const more = if (matches.capped) "+" else "";
    const text = if (matches.total == 0)
        "No results"
    else
        std.mem.print(&bytes, "{d} of {d}{s}", .{ matches.at, matches.total, more }) catch
            unreachable;
    _ = try element.label(ctx, @src(), text, .{
        .tag = tag,
        .semantic = .status,
        .role = .small,
        .color = if (matches.total == 0) .danger else .muted,
        .wrap = .none,
    });
}

const Holder = enum { field, button };

/// The bar's own keys, before the part with the focus reads them. A button keeps its Enter. An
/// IME that composes keeps its keys.
fn take_key(ctx: *Context, src: SourceLocation, holder: Holder) Action {
    if (ctx.composing_at_begin or ctx.composition()[0].len != 0) return .none;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled or event.data != .key) continue;
        const key = event.data.key;
        const shift_only = key.mods.shift and !key.mods.ctrl and !key.mods.alt and
            !key.mods.super;
        const action: Action = switch (key.code) {
            .escape => if (key.mods.is_none()) .close else continue,
            .enter => if (holder == .button)
                continue
            else if (key.mods.is_none())
                .next
            else if (shift_only) .previous else continue,
            else => continue,
        };
        ctx.handle(event, src);
        return action;
    }
    return .none;
}
