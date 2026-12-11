//! Segmented: one choice of a few short options in a frame, all visible. The frame is one tab
//! stop with a focus ring; Left and Right move the choice to the next enabled option and stop
//! at the ends; a click on an enabled option chooses it. Each option is a `choice` named by its
//! label; with a tag, the options are `TAG.N`.
//! `if (try Segmented.new(&selected, &labels).tag("send").show(ctx, @src())) ...`, or
//! `.element()` in a tree; its `on_change` listener gets `Detail.picked`.

const std = @import("std");
const context = @import("../context.zig");
const element_file = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");

const Segmented = @This();
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const ITEMS_MAX = 16;
const TAG_BYTES_MAX = 64;

// The selection and the labels live for the statement that draws the control.
selected: *u32,
items: []const []const u8,
options: Options,

const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    accessible_label: []const u8 = "",
    /// If present, one flag per item: true makes that option inert.
    disabled_items: ?[]const bool = null,
};

/// `selected` must be an index of `items`.
pub fn new(selected: *u32, items: []const []const u8) Segmented {
    assert(items.len > 0);
    assert(items.len <= ITEMS_MAX);
    return .{ .selected = selected, .items = items, .options = .{} };
}

pub fn key(control: Segmented, value: Key) Segmented {
    var next = control;
    next.options.key = value;
    return next;
}

/// With a tag, the options are `TAG.N`.
pub fn tag(control: Segmented, value: []const u8) Segmented {
    var next = control;
    next.options.tag = value;
    return next;
}

pub fn disabled(control: Segmented, value: bool) Segmented {
    var next = control;
    next.options.disabled = value;
    return next;
}

pub fn tab_index(control: Segmented, value: u16) Segmented {
    var next = control;
    next.options.tab_index = value;
    return next;
}

/// The name of the whole control; each option is named by its label.
pub fn accessible_label(control: Segmented, value: []const u8) Segmented {
    var next = control;
    next.options.accessible_label = value;
    return next;
}

/// One flag per item: true makes that option inert. The arrows skip it.
pub fn disabled_items(control: Segmented, value: []const bool) Segmented {
    assert(value.len == control.items.len);
    var next = control;
    next.options.disabled_items = value;
    return next;
}

fn flag(flags: ?[]const bool, index: u32) bool {
    return if (flags) |values| values[index] else false;
}

/// The next enabled option from `from` toward `forward`, or `from` at the end.
fn step(from: u32, count: u32, forward: bool, off_items: ?[]const bool) u32 {
    assert(from < count);
    var at = from;
    for (0..count) |_| {
        if (forward) {
            if (at + 1 == count) return from;
            at += 1;
        } else {
            if (at == 0) return from;
            at -= 1;
        }
        if (!flag(off_items, at)) return at;
    }
    return from;
}

/// Draws the control. True when `selected` changed.
pub fn show(control: Segmented, ctx: *Context, src: SourceLocation) Error!bool {
    const selected = control.selected;
    const items = control.items;
    const options = control.options;
    assert(items.len > 0);
    assert(items.len <= ITEMS_MAX);
    assert(selected.* < items.len);
    if (options.disabled_items) |flags| assert(flags.len == items.len);
    const count: u32 = @intCast(items.len);
    var all_off = true;
    for (0..count) |index| {
        if (!flag(options.disabled_items, @intCast(index))) all_off = false;
    }
    const off = options.disabled or all_off;
    const id = try ctx.make_id(src, options.key);
    // The frame takes the focus, but leaves the press for the option under the pointer.
    const hit = try element_file.interact(ctx, src, id, .{
        .disabled = off,
        .tab_index = options.tab_index,
        .click = false,
    });
    const before = selected.*;
    if (hit.focused) read_keys(ctx, src, selected, count, options.disabled_items);
    const pixel = ctx.metrics.unit == .pixel;
    const frame = element_file.resolve(ctx, .segmented, .none, hit.states(false, off));
    try element_file.styled_open(ctx, id, frame, .{
        .height = if (pixel) .{ .fixed = ctx.metrics.control_height(.medium) } else .fit,
        .padding = if (pixel) .xs else .none,
        .overlay_border = pixel,
        .tag = options.tag,
        .semantic = .segmented,
        .accessible_label = options.accessible_label,
    });
    defer ctx.close();
    for (items, 0..) |text, index| {
        const number: u32 = @intCast(index);
        const option_off = off or flag(options.disabled_items, number);
        const option_id = try ctx.make_id(src, .{ .number = index });
        const option_hit = try element_file.interact(ctx, src, option_id, .{
            .tab = null,
            .disabled = option_off,
        });
        if (option_hit.clicked) selected.* = number;
        const look = element_file.resolve(
            ctx,
            .segment,
            .xs,
            option_hit.states(selected.* == number, option_off),
        );
        var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
        const option_tag = if (options.tag.len == 0)
            ""
        else
            std.mem.print(&tag_bytes, "{s}.{d}", .{ options.tag, index }) catch "";
        try element_file.styled_open(ctx, option_id, look, .{
            .padding = if (pixel) .none else .xs,
            .padding_x = if (pixel) .row_gap else null,
            .height = if (pixel) .grow else .fit,
            .align_y = .center,
            .tag = option_tag,
            .semantic = .choice,
            .accessible_label = text,
        });
        defer ctx.close();
        _ = try element_file.label(ctx, src, text, .{ .color = look.text(), .wrap = .none });
    }
    return selected.* != before;
}

fn read_keys(
    ctx: *Context,
    src: SourceLocation,
    selected: *u32,
    count: u32,
    off_items: ?[]const bool,
) void {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const pressed = switch (event.data) {
            .key => |data| data,
            else => continue,
        };
        if (!pressed.mods.is_none()) continue;
        switch (pressed.code) {
            .left => selected.* = step(selected.*, count, false, off_items),
            .right => selected.* = step(selected.*, count, true, off_items),
            else => continue,
        }
        ctx.handle(event, src);
    }
}

/// The frame slot of an element control: the selection is a window ref, not a stored pointer.
const ElementSlot = struct {
    selected_ref: elements.ViewIndex,
    items: []const []const u8,
    options: Options,
};

/// The control as an element of a tree. The element's tag, label, tab index and disabled flag
/// apply; `on_change` gets `Detail.picked`.
pub fn element(control: Segmented) elements.Element {
    const window = elements.active_window();
    const ref = window.add_ref(control.selected) orelse return .none;
    const index = window.alloc_slot(ElementSlot, .{
        .selected_ref = ref,
        .items = control.items,
        .options = control.options,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(ElementSlot, window.widget_of(node).data).*;
    const selected = window.ref_of(u32, slot.selected_ref);
    var options = slot.options;
    options.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) options.tag = meta.tag;
    options.disabled = options.disabled or meta.disabled;
    if (meta.tab_index != 0) options.tab_index = meta.tab_index;
    if (meta.label.len > 0) options.accessible_label = meta.label;
    const control: Segmented = .{ .selected = selected, .items = slot.items, .options = options };
    if (try control.show(ctx, @src()) and meta.change != .none) {
        try window.queue(meta.change, .{ .picked = selected.* });
    }
}
