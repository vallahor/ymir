//! A radio group: one choice of a few items, one tab stop for the group. While the group holds
//! the focus, the arrows select the previous or the next item, skip the disabled items and wrap
//! at the ends. A click selects an item. Each item is a 16 px circle with an 8 px accent dot
//! when it is selected ("(•)" and "( )" in cells), and its label.
//!
//! `RadioGroup.new(key).items(&.{ "A", "B" }).selected(&choice).show(ctx, @src())` draws it and
//! is true when the choice changed.

const RadioGroup = @This();
const std = @import("std");
const metrics = @import("ymui").metrics;
const id_file = @import("ymui").id;
const context = @import("ymui").context;
const element = @import("ymui").element;
const component = @import("ymui").component;

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const States = @import("ymui").style.States;
const assert = std.debug.assert;

/// The most items of one group: a longer choice is a select.
pub const items_max = 64;
/// The bytes of an item's tag: the group's tag, a dot and the item number.
const tag_bytes_max = 64;

const CIRCLE_PIXELS: f32 = 16;
const DOT_PIXELS: f32 = 8;

key: Key = .none,
labels: []const []const u8 = &.{},
/// The selected item; `show` needs it. It lives for the frame that draws the group.
choice: ?*u32 = null,
look: Look = .{},

const Look = struct {
    tag: []const u8 = "",
    accessible_label: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    orientation: component.Orientation = .vertical,
    /// One flag per item: a disabled item takes no click and the arrows skip it.
    disabled_items: ?[]const bool = null,
};

pub fn new(key: Key) RadioGroup {
    return .{ .key = key };
}

/// The label of each item, in order.
pub fn items(group: RadioGroup, labels: []const []const u8) RadioGroup {
    var next = group;
    next.labels = labels;
    return next;
}

/// The index of the selected item. A value out of range shows no item on.
pub fn selected(group: RadioGroup, choice: *u32) RadioGroup {
    var next = group;
    next.choice = choice;
    return next;
}

/// The group's tag; item N gets `TAG.N`.
pub fn tag(group: RadioGroup, name: []const u8) RadioGroup {
    var next = group;
    next.look.tag = name;
    return next;
}

/// The name of the group for assistive technology.
pub fn label(group: RadioGroup, text: []const u8) RadioGroup {
    var next = group;
    next.look.accessible_label = text;
    return next;
}

pub fn disabled(group: RadioGroup, value: bool) RadioGroup {
    var next = group;
    next.look.disabled = value;
    return next;
}

pub fn tab_index(group: RadioGroup, value: u16) RadioGroup {
    var next = group;
    next.look.tab_index = value;
    return next;
}

pub fn orientation(group: RadioGroup, value: component.Orientation) RadioGroup {
    var next = group;
    next.look.orientation = value;
    return next;
}

/// One flag per item: a disabled item takes no click and the arrows skip it.
pub fn disabled_items(group: RadioGroup, flags: []const bool) RadioGroup {
    var next = group;
    next.look.disabled_items = flags;
    return next;
}

pub const Step = enum(u8) { previous, next };

/// The enabled item one step from `from`, wrapping at the ends; null when no item is enabled.
/// A `from` out of range starts before the first item (next) or after the last (previous).
pub fn step_to(from: u32, count: u32, step: Step, off_items: ?[]const bool) ?u32 {
    assert(count > 0);
    assert(count <= items_max);
    if (off_items) |flags| assert(flags.len == count);
    var at: u32 = if (from < count) from else switch (step) {
        .next => count - 1,
        .previous => 0,
    };
    for (0..count) |_| {
        at = switch (step) {
            .next => if (at + 1 == count) 0 else at + 1,
            .previous => if (at == 0) count - 1 else at - 1,
        };
        const off = if (off_items) |flags| flags[at] else false;
        if (!off) return at;
    }
    return null;
}

pub fn cell_text(on: bool) []const u8 {
    return if (on) "(•)" else "( )";
}

/// Draws the group. True when the choice changed. A choice out of range shows no item on;
/// the first arrow selects an enabled item.
pub fn show(group: RadioGroup, ctx: *Context, src: SourceLocation) Error!bool {
    const selected_item = group.choice orelse unreachable; // `selected` sets the choice.
    const labels = group.labels;
    const options = group.look;
    assert(labels.len > 0);
    assert(labels.len <= items_max);
    if (options.disabled_items) |flags| assert(flags.len == labels.len);
    const count: u32 = @intCast(labels.len);
    const before = selected_item.*;
    const id = try ctx.make_id(src, group.key);
    // The group takes the focus from a press in it; its items take the clicks.
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .click = false,
    });
    if (hit.focused) {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!key.mods.is_none()) continue;
            const step: Step = switch (key.code) {
                .up, .left => .previous,
                .down, .right => .next,
                else => continue,
            };
            ctx.handle(event, src);
            const next = step_to(selected_item.*, count, step, options.disabled_items);
            if (next) |at| selected_item.* = at;
        }
    }
    // Enter or Space selects the item with the ring when none is selected.
    const ring_item: ?u32 = if (selected_item.* < count)
        selected_item.*
    else
        step_to(count, count, .next, options.disabled_items);
    if (hit.activated and selected_item.* >= count) {
        if (ring_item) |at| selected_item.* = at;
    }
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .direction = switch (options.orientation) {
            .vertical => .column,
            .horizontal => .row,
        },
        .gap = switch (options.orientation) {
            .vertical => .xs,
            .horizontal => .md,
        },
    });
    for (labels, 0..) |text, index_usize| {
        const index: u32 = @intCast(index_usize);
        const item_off = if (options.disabled_items) |flags| flags[index] else false;
        const off = options.disabled or item_off;
        const item_id = try ctx.make_id(src, .{ .number = index });
        const item_hit = try element.interact(ctx, src, item_id, .{ .tab = null, .disabled = off });
        if (item_hit.clicked) selected_item.* = index;
        const ring = hit.ring and ring_item == index;
        var tag_bytes: [tag_bytes_max]u8 = undefined;
        // An item of a tagged group is `TAG.N`; a tag that does not fit leaves the item untagged.
        const item_tag = if (options.tag.len == 0)
            ""
        else
            std.mem.print(&tag_bytes, "{s}.{d}", .{ options.tag, index }) catch "";
        try radio_item(ctx, item_id, text, item_tag, .{
            .hover = item_hit.hovered,
            .active = item_hit.pressed,
            .on = selected_item.* == index,
            .focus = ring,
            .disabled = off,
        });
    }
    ctx.close();
    return selected_item.* != before;
}

fn radio_item(
    ctx: *Context,
    id: id_file.Id,
    text: []const u8,
    item_tag: []const u8,
    states: States,
) Error!void {
    const pixel = ctx.metrics.unit == .pixel;
    try element.box_open(ctx, id, .{
        .tag = item_tag,
        .semantic = .radio,
        .accessible_label = text,
        .states = states,
        .align_y = .center,
        .gap = .sm,
    });
    var off_states = states;
    off_states.on = false;
    var circle = element.resolve(ctx, .check, .none, off_states);
    const chosen = element.resolve(ctx, .check, .none, states);
    if (pixel) {
        // The circle keeps its plain fill; the selected item takes the accent border and dot.
        if (states.on) circle.look.border = chosen.look.border;
        circle.radius = .pill;
        const scale = ctx.metrics.line / 20;
        const side: element.Sizing = .{ .fixed = CIRCLE_PIXELS * scale };
        const circle_id = try ctx.make_id(@src(), .{ .text = "circle" });
        try element.styled_open(ctx, circle_id, circle, .{
            .width = side,
            .height = side,
            .align_x = .center,
            .align_y = .center,
            .overlay_border = true,
        });
        if (states.on) {
            const dot: element.Sizing = .{ .fixed = DOT_PIXELS * scale };
            _ = try element.box_begin(ctx, @src(), .{
                .width = dot,
                .height = dot,
                .radius = .pill,
                .fill = chosen.look.fill,
            });
            ctx.close();
        }
        ctx.close();
    } else {
        _ = try element.label(ctx, @src(), cell_text(states.on), .{
            .color = if (states.on and !states.disabled) chosen.look.fill else circle.text(),
            .wrap = .none,
        });
    }
    // A cell has no room for a ring: the label is underlined after Tab.
    const mark: metrics.Modifiers = .{ .underline = !pixel and states.focus };
    _ = try element.label(ctx, @src(), text, .{
        .color = if (states.disabled) .faint else .text,
        .mods = mark,
        .wrap = .none,
    });
    ctx.close();
}
