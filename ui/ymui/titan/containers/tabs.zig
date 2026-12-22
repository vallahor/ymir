//! A scrolling tab strip with one focus stop, and the selected tab's panel.
//! `const result = try Tabs.new(&selected, &labels).tag("views").show(ctx, @src());`, then
//! `if (try Tabs.panel_begin(ctx, @src(), selected, index, .{}))` the body and
//! `Tabs.panel_end(ctx)`. `.element()` and `Tabs.panel` put the same strip and panel in an
//! element tree; its `on_change` and `on_close` listeners run.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element_file = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const Menu = @import("../overlays/menu.zig");
const metrics = @import("ymui").metrics;
const radio = @import("../controls/radio.zig");
const scroll = @import("ymui").scroll;
const style = @import("ymui").style;

const Tabs = @This();
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const ITEMS_MAX = radio.items_max;
const TAG_BYTES_MAX = 64;
const CONTENT_GAP: metrics.Space = .md;
const TAB_ICON_SIZE: command.IconSize = .small;

pub const Variant = enum(u8) { underline, pill };

pub const SlotPosition = enum { prefix, suffix };

pub const SlotContext = struct {
    index: u32,
    position: SlotPosition,
    color: command.ColorToken,
    selected: bool,
    disabled: bool,
};

/// A caller-drawn part of the tab. Keep it non-interactive so the whole tab handles input.
pub const Slot = struct {
    /// Width in the frame's unit, not including the gap to the label.
    width: f32,
    draw: *const fn (*Context, SlotContext) Error!void,
};

pub const Content = struct {
    /// Before the label, in the color of the label.
    icon: command.Icon = .none,
    prefix: ?Slot = null,
    /// After the label, small and muted. Null shows nothing; 0 shows "0".
    count: ?u32 = null,
    suffix: ?Slot = null,

    fn has_parts(parts: Content) bool {
        return parts.icon != .none or parts.count != null or
            parts.prefix != null or parts.suffix != null;
    }

    fn width(parts: Content, ctx: *const Context, close: bool) f32 {
        const gap = ctx.metrics.gap(CONTENT_GAP);
        const lead = if (parts.icon != .none) icon_width(ctx, parts.icon) + gap else 0;
        var bytes: [COUNT_BYTES_MAX]u8 = undefined;
        const total = if (parts.count) |count|
            @ceil(ctx.text_size(.small, count_text(&bytes, count)).width) + gap
        else
            0;
        return lead + extent(parts.prefix, gap) + total + extent(parts.suffix, gap) +
            (if (close and parts.has_parts()) gap else 0);
    }

    fn extent(slot: ?Slot, gap: f32) f32 {
        const value = slot orelse return 0;
        assert(std.math.isFinite(value.width));
        assert(value.width >= 0);
        return value.width + gap;
    }
};

/// The bytes of the largest `u32`.
const COUNT_BYTES_MAX = 10;

fn count_text(bytes: *[COUNT_BYTES_MAX]u8, count: u32) []const u8 {
    return std.mem.print(bytes, "{d}", .{count}) catch unreachable;
}

fn icon_width(ctx: *const Context, icon: command.Icon) f32 {
    if (ctx.metrics.unit == .cell) return ctx.text_size(.ui, icon.glyph()).width;
    return ctx.metrics.px(TAB_ICON_SIZE.pixels(icon), 1);
}

pub const MenuPick = struct { tab: u32, item: u32 };

pub const Result = struct {
    changed: bool = false,
    /// A request to remove an item. The caller owns the list and repairs its selection.
    closed: ?u32 = null,
    menu_pick: ?MenuPick = null,
};

// The selection and the labels live for the statement that draws the strip.
selected: *u32,
items: []const []const u8,
options: Options,

const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    accessible_label: []const u8 = "",
    variant: Variant = .underline,
    width: element_file.Sizing = .grow,
    size: metrics.ControlSize = .medium,
    /// If present, each flag slice has one entry per item.
    disabled_items: ?[]const bool = null,
    closable_items: ?[]const bool = null,
    /// When supplied, one entry per item. The label is still the accessible tab name.
    content: ?[]const Content = null,
    /// One item slice per tab; an empty slice gives that tab no menu.
    menus: ?[]const []const Menu.Item = null,

    fn menu_at(options: Options, index: u32, count: u32) []const Menu.Item {
        if (options.disabled or index >= count) return &.{};
        if (flag(options.disabled_items, index)) return &.{};
        const lists = options.menus orelse return &.{};
        return lists[index];
    }

    fn content_at(options: Options, index: u32) Content {
        const slots = options.content orelse return .{};
        return slots[index];
    }
};

pub fn new(selected: *u32, items: []const []const u8) Tabs {
    assert(items.len <= ITEMS_MAX);
    return .{ .selected = selected, .items = items, .options = .{} };
}

pub fn key(strip: Tabs, value: Key) Tabs {
    var next = strip;
    next.options.key = value;
    return next;
}

/// With a tag, items are `TAG.N` and close buttons are `TAG.N.close`.
pub fn tag(strip: Tabs, value: []const u8) Tabs {
    var next = strip;
    next.options.tag = value;
    return next;
}

pub fn disabled(strip: Tabs, value: bool) Tabs {
    var next = strip;
    next.options.disabled = value;
    return next;
}

pub fn tab_index(strip: Tabs, value: u16) Tabs {
    var next = strip;
    next.options.tab_index = value;
    return next;
}

pub fn accessible_label(strip: Tabs, value: []const u8) Tabs {
    var next = strip;
    next.options.accessible_label = value;
    return next;
}

pub fn variant(strip: Tabs, value: Variant) Tabs {
    var next = strip;
    next.options.variant = value;
    return next;
}

pub fn width(strip: Tabs, value: element_file.Sizing) Tabs {
    var next = strip;
    next.options.width = value;
    return next;
}

pub fn size(strip: Tabs, value: metrics.ControlSize) Tabs {
    var next = strip;
    next.options.size = value;
    return next;
}

/// One flag per item: true makes that tab inert.
pub fn disabled_items(strip: Tabs, value: []const bool) Tabs {
    assert(value.len == strip.items.len);
    var next = strip;
    next.options.disabled_items = value;
    return next;
}

/// One flag per item: true gives that tab a close button.
pub fn closable_items(strip: Tabs, value: []const bool) Tabs {
    assert(value.len == strip.items.len);
    var next = strip;
    next.options.closable_items = value;
    return next;
}

/// One entry per item: the icon, count and slots drawn around each label.
pub fn content(strip: Tabs, value: []const Content) Tabs {
    assert(value.len == strip.items.len);
    var next = strip;
    next.options.content = value;
    return next;
}

/// One menu per item; an empty slice gives that tab no menu.
pub fn menus(strip: Tabs, value: []const []const Menu.Item) Tabs {
    assert(value.len == strip.items.len);
    var next = strip;
    next.options.menus = value;
    return next;
}

const ScrollState = struct {
    offset: f32 = 0,
    remainder: f32 = 0,
    selected: ?u32 = null,
    viewport_width: f32 = 0,
    strip_width: f32 = 0,
    menu_tab: ?u32 = null,
};

fn flag(flags: ?[]const bool, index: u32) bool {
    return if (flags) |values| values[index] else false;
}

/// Left/Right wrap over enabled tabs; Home/End choose the ends. Delete requests to close
/// the selected tab if it has a close button. A horizontal wheel (or Shift + wheel) scrolls
/// the strip without changing `selected`. Changing the selection reveals it again.
/// A selection outside `items` shows no active tab. Right press opens a tab menu without
/// selecting the tab. Shift+F10 opens the focused tab menu. The caller handles a menu pick
/// separately from Close.
pub fn show(strip: Tabs, ctx: *Context, src: SourceLocation) Error!Result {
    const selected = strip.selected;
    const items = strip.items;
    const options = strip.options;
    assert(items.len <= ITEMS_MAX);
    if (options.disabled_items) |flags| assert(flags.len == items.len);
    if (options.closable_items) |flags| assert(flags.len == items.len);
    if (options.content) |slots| assert(slots.len == items.len);
    if (options.menus) |lists| assert(lists.len == items.len);
    const count: u32 = @intCast(items.len);
    const id = try ctx.make_id(src, options.key);
    const enabled = if (count > 0)
        radio.step_to(count, count, .next, options.disabled_items)
    else
        null;
    const hit = try element_file.interact(ctx, src, id, .{
        .disabled = options.disabled or enabled == null,
        .tab_index = options.tab_index,
        .tab = .field,
        .click = false,
    });
    const before = selected.*;
    var result: Result = .{};
    try element_file.box_open(ctx, id, .{
        .tag = options.tag,
        .width = options.width,
        .semantic = .group,
        .accessible_label = options.accessible_label,
    });
    defer ctx.close();

    const state = try ctx.state(ScrollState, id, 0, .{});
    const strip_box = ctx.box_of(id);
    const focus_index = focus_item(selected.*, count, enabled, options);
    result.menu_pick = try read_menu(ctx, src, id, state, count, focus_index, options);
    if (hit.focused and state.menu_tab == null) {
        read_keys(ctx, src, selected, count, options, &result);
    }
    var faces: [ITEMS_MAX]Face = undefined;
    var strip_width: f32 = 0;
    for (items, 0..) |text, index| {
        const number: u32 = @intCast(index);
        const off = options.disabled or flag(options.disabled_items, number);
        const close_id = if (flag(options.closable_items, number))
            try ctx.make_id(@src(), .{ .number = index })
        else
            .none;
        const item_id = try ctx.make_id(tab_source(), .{ .number = index });
        const close_hit: element_file.Interaction = if (!off and close_id != .none)
            pointer_hit(ctx, src, close_id, strip_box)
        else
            .{ .id = close_id };
        const item_hit: element_file.Interaction = if (!off)
            pointer_hit(ctx, src, item_id, strip_box)
        else
            .{ .id = item_id };
        if (close_hit.clicked) result.closed = number;
        if (item_hit.clicked) selected.* = number;
        const close = close_id != .none;
        const extra = options.content_at(number).width(ctx, close);
        const face_width = item_width(ctx, text, close, options.size) + extra;
        faces[index] = .{
            .item = item_hit,
            .close = close_hit,
            .x = strip_width,
            .width = face_width,
        };
        strip_width += face_width;
    }
    result.changed = before != selected.*;
    const selected_index: ?u32 = if (selected.* < count) selected.* else null;
    const ring_index = focus_item(selected.*, count, enabled, options);
    const viewport_width = if (strip_box) |box| box.width else switch (options.width) {
        .fixed => |fixed| fixed,
        else => strip_width,
    };
    const reveal_index = if (hit.ring) ring_index else selected_index;
    const reveal = if (reveal_index) |index| faces[index] else null;
    read_scroll(ctx, src, id, state, viewport_width, strip_width, reveal_index, reveal, options);
    const clip_id = try ctx.make_id(@src(), .none);
    var clip = element_file.box_declaration(ctx, .{ .width = .grow, .clip_x = true });
    clip.clip.child_offset.x = -state.offset;
    try ctx.open(clip_id, clip, .{});
    defer ctx.close();
    for (items, faces[0..count], 0..) |text, face, index| {
        const number: u32 = @intCast(index);
        try draw_tab(ctx, text, face, number, options, .{
            .on = selected_index == number,
            .focus = hit.ring and ring_index == number,
            .hover = face.item.hovered,
            .active = face.item.pressed,
            .disabled = options.disabled or flag(options.disabled_items, number),
        });
    }
    return result;
}

/// The frame slot of an element strip: the selection is a window ref, not a stored pointer.
const ElementSlot = struct {
    selected_ref: elements.ViewIndex,
    items: []const []const u8,
    options: Options,
};

/// The strip as an element of a tree. The element's tag, label, width, size, tab index and
/// disabled flag apply; `on_change` gets `Detail.picked`, `on_close` gets `Detail.closed`.
pub fn element(strip: Tabs) elements.Element {
    const window = elements.active_window();
    const ref = window.add_ref(strip.selected) orelse return .none;
    const index = window.alloc_slot(ElementSlot, .{
        .selected_ref = ref,
        .items = strip.items,
        .options = strip.options,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(ElementSlot, window.widget_of(node).data).*;
    const selected = window.ref_of(u32, slot.selected_ref);
    var options = slot.options;
    options.key = .{ .number = @backingInt(id) };
    options.tag = meta.tag;
    options.disabled = options.disabled or meta.disabled;
    if (meta.tab_index != 0) options.tab_index = meta.tab_index;
    if (meta.label.len > 0) options.accessible_label = meta.label;
    if (meta.width != .fit) options.width = meta.width;
    if (meta.control_size_set) options.size = meta.control_size;
    const strip: Tabs = .{ .selected = selected, .items = slot.items, .options = options };
    const result = try strip.show(ctx, @src());
    if (result.changed and meta.change != .none) {
        try window.queue(meta.change, .{ .picked = selected.* });
    }
    if (result.closed) |closed| {
        if (meta.close != .none) try window.queue(meta.close, .{ .closed = closed });
    }
}

/// Opens a named panel only for `index == selected`. Call `panel_end` only on true.
pub fn panel_begin(
    ctx: *Context,
    src: SourceLocation,
    selected: u32,
    index: u32,
    options: element_file.BoxOptions,
) Error!bool {
    if (index != selected) return false;
    var box = options;
    if (box.key == .none) box.key = .{ .number = index };
    try open_panel(ctx, src, box);
    return true;
}

pub const panel_end = element_file.box_end;

/// The panel of tab `index` as an element: its children lower only when it is selected.
pub fn panel(selected: u32, index: u32) elements.Element {
    return elements.widget(.{ .lower = lower_panel, .data = @intFromBool(index == selected) });
}

fn lower_panel(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    if (window.widget_of(node).data == 0) return;
    const meta = window.meta_of(node);
    try open_panel(ctx, @src(), .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .width = if (meta.width != .fit) meta.width else .grow,
    });
    defer panel_end(ctx);
    var child = window.first_child(node);
    while (child != .none) : (child = window.next_of(child)) {
        _ = try window.lower(child);
    }
}

fn open_panel(ctx: *Context, src: SourceLocation, options: element_file.BoxOptions) Error!void {
    var box = options;
    box.semantic = .group;
    box.direction = .column;
    _ = try element_file.box_begin(ctx, src, box);
}

const Face = struct {
    item: element_file.Interaction,
    close: element_file.Interaction,
    x: f32,
    width: f32,
};

fn tab_source() SourceLocation {
    return @src();
}

fn tab_id(strip: Id, index: u32) Id {
    return id_file.make(strip, tab_source(), .{ .number = index });
}

fn focus_item(selected: u32, count: u32, enabled: ?u32, options: Options) ?u32 {
    if (selected < count and !flag(options.disabled_items, selected)) return selected;
    return enabled;
}

fn read_menu(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *ScrollState,
    count: u32,
    focus_index: ?u32,
    options: Options,
) Error!?MenuPick {
    var origin: ?metrics.Point = null;
    if (state.menu_tab == null and options.menus != null and !options.disabled) {
        if (menu_trigger(ctx, src, id, count, focus_index, options)) |trigger| {
            state.menu_tab = trigger.tab;
            origin = trigger.origin;
            ctx.focus = id;
            ctx.drop_presses(src);
        }
    }
    const index = state.menu_tab orelse return null;
    const items = options.menu_at(index, count);
    var open = items.len > 0;
    const response = try Menu.new().origin(origin)
        .show(ctx, @src(), tab_id(id, index), &open, items);
    if (!open) state.menu_tab = null;
    const item = response.picked orelse return null;
    return .{ .tab = index, .item = item };
}

const MenuTrigger = struct { tab: u32, origin: ?metrics.Point = null };

fn menu_trigger(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    count: u32,
    focus_index: ?u32,
    options: Options,
) ?MenuTrigger {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    assert(count <= ITEMS_MAX);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |pressed| {
                if (ctx.focus != id) continue;
                if (pressed.code != .f10 or !pressed.mods.eql(.{ .shift = true })) continue;
                const index = focus_index orelse continue;
                if (options.menu_at(index, count).len == 0) continue;
                const anchor = tab_id(id, index);
                if (ctx.box_of(anchor) == null) continue;
                ctx.handle(event, src);
                return .{ .tab = index };
            },
            .mouse => |mouse| {
                if (mouse.button != .right or mouse.action != .press) continue;
                for (0..count) |number| {
                    const index: u32 = @intCast(number);
                    if (options.menu_at(index, count).len == 0) continue;
                    const target = ctx.target_of(tab_id(id, index)) orelse continue;
                    if (ctx.match(event, target, src) != .yes) continue;
                    ctx.handle(event, src);
                    return .{ .tab = index, .origin = mouse.position };
                }
            },
            else => {},
        }
    }
    return null;
}

fn read_keys(
    ctx: *Context,
    src: SourceLocation,
    selected: *u32,
    count: u32,
    options: Options,
    result: *Result,
) void {
    assert(count > 0);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const pressed = switch (event.data) {
            .key => |data| data,
            else => continue,
        };
        if (!pressed.mods.is_none()) continue;
        const from, const step: radio.Step = switch (pressed.code) {
            .left => .{ selected.*, .previous },
            .right => .{ selected.*, .next },
            .home => .{ count, .next },
            .end => .{ count, .previous },
            .delete => {
                const index = selected.*;
                if (index >= count) continue;
                if (flag(options.disabled_items, index)) continue;
                if (!flag(options.closable_items, index)) continue;
                result.closed = index;
                ctx.handle(event, src);
                continue;
            },
            else => continue,
        };
        selected.* = radio.step_to(from, count, step, options.disabled_items) orelse selected.*;
        ctx.handle(event, src);
    }
}

fn read_scroll(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *ScrollState,
    viewport_width: f32,
    strip_width: f32,
    selected: ?u32,
    reveal: ?Face,
    options: Options,
) void {
    const max = @max(0, strip_width - viewport_width);
    if (state.selected != selected or state.viewport_width != viewport_width or
        state.strip_width != strip_width)
    {
        if (reveal) |face| {
            const first = @min(face.x, face.x + face.width - viewport_width);
            const last = face.x;
            state.offset = std.math.clamp(state.offset, first, last);
        }
    }
    state.selected = selected;
    state.viewport_width = viewport_width;
    state.strip_width = strip_width;
    state.offset = std.math.clamp(state.offset, 0, max);
    if (options.disabled or max == 0) return;
    const target = ctx.target_of(id) orelse return;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        const wheel = switch (event.data) {
            .wheel => |wheel| wheel,
            else => continue,
        };
        if (ctx.match(event, target, src) != .yes) continue;
        const sideways = scroll.wheel_axes(wheel)[1];
        if (!std.math.isFinite(sideways) or sideways == 0) continue;
        if (sideways < 0 and state.offset == 0) continue;
        if (sideways > 0 and state.offset == max) continue;
        const lines: f32 = @floatFromInt(scroll.wheel_rows(&state.remainder, sideways));
        state.offset = std.math.clamp(state.offset + lines * ctx.metrics.line, 0, max);
        if (state.offset == 0 or state.offset == max) state.remainder = 0;
        ctx.handle(event, src);
    }
}

fn pointer_hit(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    clip: ?metrics.Rect,
) element_file.Interaction {
    var hit: element_file.Interaction = .{ .id = id };
    var target = ctx.target_of(id) orelse return hit;
    // Clip the target itself so even a captured release must land inside the strip.
    if (clip) |box| {
        const x = @max(target.box.x, box.x);
        const y = @max(target.box.y, box.y);
        const right = @min(target.box.x + target.box.width, box.x + box.width);
        const bottom = @min(target.box.y + target.box.height, box.y + box.height);
        target.box = .{
            .x = x,
            .y = y,
            .width = @max(0, right - x),
            .height = @max(0, bottom - y),
        };
    }
    hit.clicked = element_file.clicked(ctx, src, target);
    hit.hovered = ctx.hovered(target);
    hit.pressed = ctx.capture == id and ctx.pointer_down;
    return hit;
}

fn item_width(
    ctx: *const Context,
    text: []const u8,
    close: bool,
    control_size: metrics.ControlSize,
) f32 {
    const label = ctx.measure.?.label(.{}, text).width;
    const padding: f32 = @floatFromInt(ctx.metrics.space(.md));
    const cell = ctx.metrics.unit == .cell;
    const close_width = if (cell) 1 else ctx.metrics.control_height(control_size);
    return @ceil(label) + 2 * padding + (if (close) close_width else 0);
}

fn draw_tab(
    ctx: *Context,
    text: []const u8,
    face: Face,
    index: u32,
    options: Options,
    states: style.States,
) Error!void {
    const pixel = ctx.metrics.unit == .pixel;
    const pill = options.variant == .pill;
    var look = element_file.resolve(ctx, if (pill) .subtle else .tabs_item_look, .none, states);
    look.radius = if (pill) .pill else .none;
    look.border = if (pixel and states.focus) .focus else .none;
    if (states.focus) look.look.border = .focus;
    var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
    const tab_tag = if (options.tag.len == 0)
        ""
    else
        std.mem.print(&tag_bytes, "{s}.{d}", .{ options.tag, index }) catch "";
    try element_file.styled_open(ctx, face.item.id, look, .{
        .tag = tab_tag,
        .semantic = .tab,
        .accessible_label = text,
        .direction = .column,
        .overlay_border = true,
        .width = .{ .fixed = face.width },
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
    });
    defer ctx.close();
    const underline = options.variant == .underline and states.on and !states.disabled;
    {
        const slots = options.content_at(index);
        const rich = slots.has_parts();
        _ = try element_file.box_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .align_y = .center,
            .padding_x = .md,
            .gap = if (rich) CONTENT_GAP else .none,
        });
        defer ctx.close();
        var slot_context: SlotContext = .{
            .index = index,
            .position = .prefix,
            .color = look.text(),
            .selected = states.on,
            .disabled = states.disabled,
        };
        if (slots.icon != .none) {
            _ = try element_file.label(ctx, @src(), slots.icon.glyph(), .{
                .icon = slots.icon,
                .icon_size = TAB_ICON_SIZE,
                .color = look.text(),
                .wrap = .none,
            });
        }
        if (slots.prefix) |slot| try draw_slot(ctx, slot, slot_context);
        _ = try element_file.label(ctx, @src(), text, .{
            .color = look.text(),
            .mods = .{ .underline = !pixel and (underline or states.focus) },
            .wrap = .none,
        });
        if (slots.count) |count| {
            var bytes: [COUNT_BYTES_MAX]u8 = undefined;
            _ = try element_file.label(ctx, @src(), count_text(&bytes, count), .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
        }
        slot_context.position = .suffix;
        if (slots.suffix) |slot| try draw_slot(ctx, slot, slot_context);
        if (face.close.id != .none) {
            try draw_close(ctx, face.close, tab_tag, options, states.disabled, rich);
        }
    }
    if (pixel and underline) {
        _ = try element_file.box_begin(ctx, @src(), .{
            .width = .grow,
            .height = .{ .fixed = @floatFromInt(ctx.metrics.border(.focus)) },
            .fill = .accent,
        });
        ctx.close();
    }
}

fn draw_slot(ctx: *Context, slot: Slot, slot_context: SlotContext) Error!void {
    _ = try element_file.box_begin(ctx, @src(), .{
        .key = .{ .number = @backingInt(slot_context.position) },
        .width = .{ .fixed = slot.width },
        .height = .grow,
        .align_y = .center,
        .clip_x = true,
        .clip_y = true,
    });
    defer element_file.box_end(ctx);
    try slot.draw(ctx, slot_context);
}

fn draw_close(
    ctx: *Context,
    hit: element_file.Interaction,
    tab_tag: []const u8,
    options: Options,
    off: bool,
    rich: bool,
) Error!void {
    const close: command.Icon = .close;
    var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
    const close_tag = if (tab_tag.len == 0)
        ""
    else
        std.mem.print(&tag_bytes, "{s}.close", .{tab_tag}) catch "";
    const look = element_file.resolve(ctx, .icon, .none, hit.states(false, off));
    try element_file.styled_open(ctx, hit.id, look, .{
        .tag = close_tag,
        .semantic = .button,
        .accessible_label = "Close tab",
        .width = .{ .fixed = ctx.metrics.control_height(options.size) },
        .height = .grow,
        // Keep the hit target wide, but put the glyph one gap after the content.
        .align_x = if (rich) .start else .center,
        .align_y = .center,
    });
    _ = try element_file.label(ctx, @src(), close.glyph(), .{
        .icon = close,
        .color = look.text(),
        .icon_size = .small,
        .wrap = .none,
    });
    ctx.close();
}
