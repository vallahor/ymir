//! Select: a field with the `.input` look that shows the chosen item and a chevron, and opens a
//! list of the items in a `.menu` layer below it. Enter, Space, Down or a click opens the list.
//! In the list, Up, Down, Home and End move the highlight, a letter jumps to the next item that
//! starts with it, Enter picks and closes, and Escape or a click outside closes; the focus goes
//! back to the field. `.filter(&buffer)` makes a combobox: a filter input at the top of the
//! list holds the focus, and only the items that match the filter show. `Select.multiple` picks
//! several items. `try Select.new(&selected, items).tag("theme").show(ctx, @src())` draws it in
//! a begin/end screen; `.element()` puts the same select in an element tree, where `on_change`
//! gets `Detail.picked` and `on_submit` runs on the footer button.

const std = @import("std");
const metrics = @import("../metrics.zig");
const command = @import("../command.zig");
const id_file = @import("../id.zig");
const context = @import("../context.zig");
const element_file = @import("../element.zig");
const elements = @import("../elements.zig");
const component = @import("../component.zig");
const Button = @import("button.zig");
const IconButton = @import("icon_button.zig");
const layer = @import("../layer.zig");
const scroll = @import("../scroll.zig");
const text_input = @import("../text_input.zig");

const Select = @This();
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

/// The most rows of an open list; the items after them do not show.
pub const items_max = 256;
/// A longer list scrolls, with this many rows in view.
pub const rows_visible_max = 12;
/// The bytes of a generated tag: the select's tag, a dot and a row number.
const tag_bytes_max = 64;
/// The field width in pixels at scale 1 when the options give none.
const WIDTH_PIXELS: f32 = 150;
/// The field width in cells when the options give none: about 150 px of text.
const WIDTH_CELLS: f32 = 20;
const FIELD_HEIGHT_PIXELS: f32 = 28;

pub const ChoiceSet = std.bit_set.Static(items_max);

/// A header starts a group that ends at the next header or at the end of the choices.
pub const ChoiceGroup = struct { first: u32, title: []const u8 };

pub const Trigger = struct {
    first: ?u32,
    count: u32,
    color: command.ColorToken,
    field: Id = .none,
};

pub const Options = struct {
    key: Key = .none,
    /// The field's tag; the list is `TAG.list`, its rows `TAG.N` (N is the item index) and the
    /// filter of a combobox `TAG.filter`.
    tag: []const u8 = "",
    accessible_label: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    /// The text of the field while no item is chosen.
    placeholder: []const u8 = "",
    /// The field width in the frame's unit; null: 150 px, or 20 cells.
    width: ?f32 = null,
    /// Grow to fill the parent width instead of a fixed field width.
    full_width: bool = false,
    /// Text drawn in the field instead of the chosen item's list label; empty uses the item label.
    value_label: []const u8 = "",
    /// Override text color of the field value when enabled; null uses the style's text color.
    value_color: ?command.ColorToken = null,
    /// True: Tab and Shift+Tab step through the open list without leaving it.
    tab_navigates: bool = false,
    invalid: bool = false,
    /// Groups are in ascending order of `first`. A group with no match has no header.
    groups: []const ChoiceGroup = &.{},
    disabled_items: ChoiceSet = .empty,
    clearable: bool = false,
    /// Show this message instead of rows when no choice matches.
    empty_label: []const u8 = "",
    search_placeholder: []const u8 = "",
    /// Draw the trigger face in the field. The field still owns input and focus.
    trigger: ?*const fn (*Context, Trigger) Error!void = null,
    /// A button below the rows and their scroll area. It closes the popup on activation.
    footer_label: []const u8 = "",
};

pub const Result = struct {
    changed: bool = false,
    cleared: bool = false,
    footer_fired: bool = false,
    open: bool = false,
};

selection: Selection,
items: []const []const u8,
/// A combobox: the filter text of its list.
filter_buffer: ?*text_input.TextBuffer = null,
options: Options = .{},

/// Pick one of `items`. A `selected` out of range shows the placeholder; Clear sets it to
/// `maxInt(u32)`.
pub fn new(selected: *u32, items: []const []const u8) Select {
    return .{ .selection = .{ .single = selected }, .items = items };
}

/// Pick several of `items`. Clicking a row or pressing Enter toggles it without closing the
/// list. Bits refer to positions in `items`.
pub fn multiple(selected: *ChoiceSet, items: []const []const u8) Select {
    assert(items.len <= items_max);
    return .{ .selection = .{ .multiple = selected }, .items = items };
}

/// A filter input at the top of the open list: it keeps the items that match it (see
/// `matches`), in their order; Enter picks the highlighted match.
pub fn filter(select: Select, buffer: *text_input.TextBuffer) Select {
    var next = select;
    next.filter_buffer = buffer;
    return next;
}

/// All the options at once.
pub fn with(select: Select, options: Options) Select {
    var next = select;
    next.options = options;
    return next;
}

pub fn key(select: Select, value: Key) Select {
    var next = select;
    next.options.key = value;
    return next;
}

pub fn tag(select: Select, value: []const u8) Select {
    var next = select;
    next.options.tag = value;
    return next;
}

pub fn accessible_label(select: Select, value: []const u8) Select {
    var next = select;
    next.options.accessible_label = value;
    return next;
}

pub fn disabled(select: Select, value: bool) Select {
    var next = select;
    next.options.disabled = value;
    return next;
}

pub fn placeholder(select: Select, value: []const u8) Select {
    var next = select;
    next.options.placeholder = value;
    return next;
}

pub fn width(select: Select, value: f32) Select {
    assert(value > 0);
    var next = select;
    next.options.width = value;
    return next;
}

pub fn full_width(select: Select, value: bool) Select {
    var next = select;
    next.options.full_width = value;
    return next;
}

pub fn value_label(select: Select, value: []const u8) Select {
    var next = select;
    next.options.value_label = value;
    return next;
}

pub fn value_color(select: Select, value: command.ColorToken) Select {
    var next = select;
    next.options.value_color = value;
    return next;
}

pub fn tab_navigates(select: Select, value: bool) Select {
    var next = select;
    next.options.tab_navigates = value;
    return next;
}

pub fn empty_label(select: Select, value: []const u8) Select {
    var next = select;
    next.options.empty_label = value;
    return next;
}

pub fn search_placeholder(select: Select, value: []const u8) Select {
    var next = select;
    next.options.search_placeholder = value;
    return next;
}

/// Draws the select. `changed` is true when the selection changed.
pub fn show(select: Select, ctx: *Context, src: SourceLocation) Error!Result {
    assert_choices(select.items, select.options.groups, select.selection == .multiple);
    const items = select.items;
    return pick_list(ctx, src, select.selection, items, select.filter_buffer, select.options);
}

/// The frame slot of an element select: the selection and the filter are window refs, not
/// stored pointers.
const ElementSlot = struct {
    selected_ref: elements.ViewIndex,
    multiple: bool,
    filter_ref: ?elements.ViewIndex,
    items: []const []const u8,
    options: Options,
};

/// The select as an element of a tree. The element's tag, label, fixed width, tab index and
/// disabled flag apply; `on_change` gets `Detail.picked` (the index of a single select, the
/// count of a multiple one), `on_submit` runs on the footer button.
pub fn element(select: Select) elements.Element {
    const window = elements.active_window();
    const selected_ref = switch (select.selection) {
        .single => |value| window.add_ref(value),
        .multiple => |set| window.add_ref(set),
    } orelse return .none;
    var filter_ref: ?elements.ViewIndex = null;
    if (select.filter_buffer) |buffer| filter_ref = window.add_ref(buffer) orelse return .none;
    const index = window.alloc_slot(ElementSlot, .{
        .selected_ref = selected_ref,
        .multiple = select.selection == .multiple,
        .filter_ref = filter_ref,
        .items = select.items,
        .options = select.options,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(ElementSlot, window.widget_of(node).data).*;
    const selection: Selection = if (slot.multiple)
        .{ .multiple = window.ref_of(ChoiceSet, slot.selected_ref) }
    else
        .{ .single = window.ref_of(u32, slot.selected_ref) };
    var options = slot.options;
    options.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) options.tag = meta.tag;
    options.disabled = options.disabled or meta.disabled;
    if (meta.tab_index != 0) options.tab_index = meta.tab_index;
    if (meta.label.len > 0) options.accessible_label = meta.label;
    switch (meta.width) {
        .fixed => |fixed| options.width = fixed,
        else => {},
    }
    const filter_buffer = if (slot.filter_ref) |ref|
        window.ref_of(text_input.TextBuffer, ref)
    else
        null;
    const select: Select = .{
        .selection = selection,
        .items = slot.items,
        .filter_buffer = filter_buffer,
        .options = options,
    };
    const result = try select.show(ctx, @src());
    if (result.changed and meta.change != .none) {
        const picked: u32 = switch (selection) {
            .single => |value| value.*,
            .multiple => |set| @intCast(set.count()),
        };
        try window.queue(meta.change, .{ .picked = picked });
    }
    if (result.footer_fired and meta.submit != .none) try window.queue(meta.submit, .submitted);
}

const Selection = union(enum) {
    single: *u32,
    multiple: *ChoiceSet,

    fn summary(selection: Selection, count: usize, color: command.ColorToken) Trigger {
        switch (selection) {
            .single => |index| return .{
                .first = if (index.* < count) index.* else null,
                .count = if (index.* < count) 1 else 0,
                .color = color,
            },
            .multiple => |set| {
                var result: Trigger = .{ .first = null, .count = 0, .color = color };
                var indices = set.iterator(.{});
                while (indices.next()) |index| {
                    if (index >= count) break;
                    if (result.first == null) result.first = @intCast(index);
                    result.count += 1;
                }
                return result;
            },
        }
    }

    fn has(selection: Selection, index: u32) bool {
        return switch (selection) {
            .single => |value| value.* == index,
            .multiple => |set| set.isSet(index),
        };
    }
};

/// The state of one select between frames.
const ListState = struct {
    open: bool = false,
    /// The row of the highlight among the rows that show.
    highlight: u32 = 0,
    /// The filter input takes the focus in the next frame (a combobox that opened).
    focus_filter: bool = false,
    /// The filter input of the last frame; `.none` for a select.
    filter: Id = .none,
    /// The list card of the last frame: a press outside it and the field closes the list.
    card: Id = .none,
    clear_button: Id = .none,
    footer: Id = .none,

    fn accessory_focused(state: *const ListState, focus: Id) bool {
        return focus != .none and (focus == state.footer or focus == state.clear_button);
    }
};

/// The rows that show: at most `items_max` item indices, in item order.
const Rows = struct {
    indices: [items_max]u32 = undefined,
    count: u32 = 0,

    fn slice(rows: *const Rows) []const u32 {
        return rows.indices[0..rows.count];
    }

    fn seek(rows: *const Rows, options: Options, from: u32, way: Seek) ?u32 {
        if (from >= rows.count) return null;
        const count = if (way == .up) from + 1 else rows.count - from;
        for (0..count) |step| {
            const offset: u32 = @intCast(step);
            const row = if (way == .up) from - offset else from + offset;
            if (!disabled_item(options, rows.indices[row])) return row;
        }
        return null;
    }

    /// The row of item `index`, or null when it does not show.
    fn row_of(rows: *const Rows, index: u32) ?u32 {
        for (rows.slice(), 0..) |item, row| {
            if (item == index) return @intCast(row);
        }
        return null;
    }
};

const Seek = enum { up, down };

fn disabled_item(options: Options, index: u32) bool {
    return index < items_max and options.disabled_items.isSet(index);
}

fn rows_of(items: []const []const u8, query: []const u8) Rows {
    var rows: Rows = .{};
    for (items, 0..) |item, index| {
        if (rows.count == items_max) break;
        if (!matches(item, query)) continue;
        rows.indices[rows.count] = @intCast(index);
        rows.count += 1;
    }
    assert(rows.count <= items_max);
    return rows;
}

/// Every byte of `query` is in `item`, in order, ignoring ASCII case. An empty query matches.
pub fn matches(item: []const u8, query: []const u8) bool {
    var at: usize = 0;
    for (query) |wanted| {
        const lowered = std.ascii.toLower(wanted);
        while (at < item.len and std.ascii.toLower(item[at]) != lowered) at += 1;
        if (at == item.len) return false;
        at += 1;
    }
    assert(at <= item.len);
    return true;
}

/// The next row after `from` whose item starts with `letter` (ASCII case ignored), wrapping.
pub fn type_ahead(items: []const []const u8, rows: []const u32, from: u32, letter: u8) ?u32 {
    return type_ahead_enabled(items, rows, from, letter, .{});
}

fn type_ahead_enabled(
    items: []const []const u8,
    rows: []const u32,
    from: u32,
    letter: u8,
    options: Options,
) ?u32 {
    assert(rows.len <= items_max);
    const count: u32 = @intCast(rows.len);
    if (count == 0) return null;
    const lowered = std.ascii.toLower(letter);
    for (1..count + 1) |offset_usize| {
        const offset: u32 = @intCast(offset_usize);
        const row = (from + offset) % count;
        if (disabled_item(options, rows[row])) continue;
        const item = items[rows[row]];
        if (item.len > 0 and std.ascii.toLower(item[0]) == lowered) return row;
    }
    return null;
}

fn assert_choices(items: []const []const u8, groups: []const ChoiceGroup, bits: bool) void {
    // A single select shows the first `items_max` items; the bits of a multiple one hold all.
    if (bits) assert(items.len <= items_max);
    assert(groups.len <= items.len);
    for (groups, 0..) |group, index| {
        assert(group.first < items.len);
        if (index > 0) assert(groups[index - 1].first < group.first);
    }
}

fn tag_with(
    buffer: *[tag_bytes_max]u8,
    tag_text: []const u8,
    suffix: []const u8,
    number: ?u32,
) []const u8 {
    if (tag_text.len == 0) return "";
    // A tag that does not fit gets no suffix tag: tests use short tags.
    if (number) |n| return std.mem.print(buffer, "{s}.{d}", .{ tag_text, n }) catch "";
    return std.mem.print(buffer, "{s}.{s}", .{ tag_text, suffix }) catch "";
}

fn pick_list(
    ctx: *Context,
    src: SourceLocation,
    selection: Selection,
    items: []const []const u8,
    filter_text: ?*text_input.TextBuffer,
    options: Options,
) Error!Result {
    assert(items.len <= std.math.maxInt(u32));
    const field = options;
    if (options.clearable) {
        _ = try component.row_begin(ctx, src, .{
            .key = field.key,
            .gap = .xs,
            .align_y = .center,
        });
    }
    defer if (options.clearable) component.row_end(ctx);
    const id = try ctx.make_id(src, field.key);
    const state = try ctx.state(ListState, id, 0, .{});
    if (field.disabled) state.open = false;
    const owner = if (filter_text != null) state.filter else id;
    if (state.open and !state.focus_filter and ctx.focus != id and
        (ctx.focus == .none or ctx.focus != owner) and !state.accessory_focused(ctx.focus))
    {
        state.open = false;
    }
    var frame: PickFrame = .{ .selection = selection, .options = options };
    var rows = rows_of(items, if (filter_text) |buffer| buffer.text() else "");
    if (state.open) {
        state.highlight = rows.seek(options, @min(state.highlight, rows.count -| 1), .down) orelse
            rows.seek(options, rows.count -| 1, .up) orelse 0;
        list_events(ctx, src, id, state, owner, items, &rows, filter_text != null, &frame);
    }
    const hit = try element_file.interact(ctx, src, id, .{
        .disabled = field.disabled,
        .tab_index = field.tab_index,
    });
    if (state.open) {
        if (hit.clicked) close(ctx, state, id);
    } else if (!field.disabled and (hit.fired() or (hit.focused and take_down(ctx, src)))) {
        if (filter_text) |buffer| buffer.set("") catch unreachable; // An empty text always fits.
        rows = rows_of(items, "");
        state.open = true;
        const first = selection.summary(items.len, .text).first;
        const selected_row = if (first) |index| rows.row_of(index) orelse 0 else 0;
        state.highlight = rows.seek(options, selected_row, .down) orelse
            rows.seek(options, rows.count -| 1, .up) orelse 0;
        state.focus_filter = filter_text != null;
        ctx.refresh(@src());
    }
    try draw_field(ctx, id, hit, selection, items, options, state.open);
    if (state.open) try draw_list(ctx, src, id, state, items, &rows, filter_text, &frame);
    ctx.close();
    state.clear_button = .none;
    if (options.clearable and selection.summary(items.len, .text).count != 0) {
        try draw_clear(ctx, id, state, &frame);
    }
    frame.result.open = state.open;
    return frame.result;
}

const PickFrame = struct {
    selection: Selection,
    options: Options,
    result: Result = .{},
};

fn draw_clear(ctx: *Context, id: Id, state: *ListState, frame: *PickFrame) Error!void {
    const clear_src = @src();
    const options = frame.options;
    const clear_id = try ctx.make_id(clear_src, .none);
    state.clear_button = clear_id;
    const hit = try element_file.interact(ctx, clear_src, clear_id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    var tag_bytes: [tag_bytes_max]u8 = undefined;
    if (try IconButton.button(ctx, clear_src, .close, .{
        .tag = tag_with(&tag_bytes, options.tag, "clear", null),
        .accessible_label = "Clear selection",
        .interaction = hit,
        .disabled = options.disabled,
        .variant = .secondary,
        .size = .medium,
    })) {
        switch (frame.selection) {
            .single => |value| value.* = std.math.maxInt(u32),
            .multiple => |set| set.* = .empty,
        }
        frame.result.changed = true;
        frame.result.cleared = true;
        close(ctx, state, id);
    }
}

/// Down on a focused, closed field: it opens the list.
fn take_down(ctx: *Context, src: SourceLocation) bool {
    var taken = false;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        const pressed = switch (event.data) {
            .key => |pressed| pressed,
            else => continue,
        };
        if (!pressed.mods.is_none() or pressed.code != .down) continue;
        ctx.handle(event, src);
        taken = true;
    }
    return taken;
}

fn close(ctx: *Context, state: *ListState, id: Id) void {
    state.open = false;
    state.focus_filter = false;
    ctx.focus = id;
    ctx.refresh(@src());
}

fn pick(ctx: *Context, state: *ListState, id: Id, rows: *const Rows, frame: *PickFrame) void {
    if (rows.count == 0) {
        if (frame.selection == .single and frame.options.empty_label.len == 0) {
            close(ctx, state, id);
        }
        return;
    }
    const index = rows.indices[state.highlight];
    if (disabled_item(frame.options, index)) return;
    switch (frame.selection) {
        .single => |value| {
            frame.result.changed = frame.result.changed or value.* != index;
            value.* = index;
            close(ctx, state, id);
        },
        .multiple => |set| {
            set.toggle(index);
            frame.result.changed = true;
            ctx.refresh(@src());
        },
    }
}

/// The keys of the open list and the presses outside it.
fn list_events(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *ListState,
    owner: Id,
    items: []const []const u8,
    rows: *const Rows,
    filtered: bool,
    frame: *PickFrame,
) void {
    for (ctx.frame_events()) |*event| {
        if (!state.open) break;
        switch (event.data) {
            .key => |pressed| {
                if (event.handled) continue;
                if (pressed.mods.ctrl or pressed.mods.alt or pressed.mods.super) continue;
                if (pressed.code == .escape and state.accessory_focused(ctx.focus)) {
                    ctx.handle(event, src);
                    close(ctx, state, id);
                    continue;
                }
                if (ctx.focus != owner and !state.focus_filter) continue;
                const last = rows.count -| 1;
                const options = frame.options;
                switch (pressed.code) {
                    .up => state.highlight = rows.seek(options, state.highlight -| 1, .up) orelse
                        state.highlight,
                    .down => state.highlight = rows.seek(options, state.highlight + 1, .down) orelse
                        state.highlight,
                    .home => state.highlight = rows.seek(options, 0, .down) orelse state.highlight,
                    .end => state.highlight = rows.seek(options, last, .up) orelse state.highlight,
                    .tab => {
                        if (!options.tab_navigates) continue;
                        if (rows.count > 0) {
                            const cur = state.highlight;
                            if (pressed.mods.shift) {
                                const prev = if (cur == 0) last else cur - 1;
                                state.highlight = rows.seek(options, prev, .up) orelse
                                    rows.seek(options, last, .up) orelse cur;
                            } else {
                                const next = if (cur >= last) 0 else cur + 1;
                                state.highlight = rows.seek(options, next, .down) orelse
                                    rows.seek(options, 0, .down) orelse cur;
                            }
                        }
                    },
                    .enter => pick(ctx, state, id, rows, frame),
                    .escape => close(ctx, state, id),
                    .codepoint => {
                        // In a combobox the letters go to the filter.
                        if (filtered) continue;
                        if (pressed.codepoint == ' ') {
                            pick(ctx, state, id, rows, frame);
                        } else if (pressed.codepoint < 0x80) {
                            const letter: u8 = @intCast(pressed.codepoint);
                            const row = type_ahead_enabled(
                                items,
                                rows.slice(),
                                state.highlight,
                                letter,
                                options,
                            );
                            if (row) |at| state.highlight = at;
                        }
                    },
                    else => continue,
                }
                ctx.handle(event, src);
            },
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                if (inside(ctx, id, mouse.position)) continue;
                if (inside(ctx, state.card, mouse.position)) continue;
                if (inside(ctx, state.clear_button, mouse.position)) continue;
                // Nothing under a dismissing press takes it or the focus.
                ctx.drop_presses(src);
                close(ctx, state, id);
            },
            .focus_lost => close(ctx, state, id),
            else => continue,
        }
    }
}

fn inside(ctx: *const Context, id: Id, point: metrics.Point) bool {
    if (id == .none) return false;
    const box = ctx.box_of(id) orelse return false;
    return box.contains(point);
}

fn field_width(ctx: *const Context, options: Options) f32 {
    const raw = if (options.width) |fixed_width| blk: {
        assert(fixed_width > 0);
        break :blk fixed_width;
    } else switch (ctx.metrics.unit) {
        .pixel => WIDTH_PIXELS * ctx.metrics.line / 20,
        .cell => WIDTH_CELLS,
    };
    if (ctx.metrics.unit != .pixel) return raw;
    const min_w = ctx.metrics.px(80, 12);
    const avail = @max(min_w, ctx.metrics.size.width - ctx.metrics.px(48, 4));
    return @min(raw, avail);
}

fn draw_field(
    ctx: *Context,
    id: Id,
    hit: element_file.Interaction,
    selection: Selection,
    items: []const []const u8,
    options: Options,
    open: bool,
) Error!void {
    const field = options;
    const pixel = ctx.metrics.unit == .pixel;
    var states = hit.states(open, field.disabled);
    states.invalid = field.invalid;
    var look = element_file.resolve(ctx, .input, .sm, states);
    if (pixel) {
        look.radius = .round;
        if (!field.disabled and (open or hit.hovered)) look.look.fill = .selection;
        if (!field.disabled and open and !hit.ring and !field.invalid) {
            look.look.border = .border_focus;
        }
    } else {
        // A one-line terminal field has no rows for a frame; the focus fill marks it.
        look.border = .none;
    }
    var value = selection.summary(items.len, look.text());
    if (field.disabled) {
        value.color = .faint;
    } else if (field.value_color) |custom| {
        value.color = custom;
    } else if (value.first == null and field.value_label.len == 0) {
        value.color = .muted;
    }
    const label = if (field.value_label.len > 0)
        field.value_label
    else if (value.first) |index|
        items[index]
    else
        field.placeholder;
    const a11y_label = if (field.accessible_label.len > 0) field.accessible_label else label;
    try element_file.styled_open(ctx, id, look, .{
        .tag = field.tag,
        .semantic = .choice,
        .accessible_label = a11y_label,
        .width = if (field.full_width) .grow else .{ .fixed = field_width(ctx, field) },
        .height = if (pixel) .{ .fixed = FIELD_HEIGHT_PIXELS * ctx.metrics.line / 20 } else .fit,
        .padding_left = if (pixel) .md else .sm,
        .padding_right = if (pixel) .field_side_pad else .sm,
        .gap = if (pixel) .field_side_pad else .sm,
        .align_y = .center,
        .overlay_border = pixel,
        .clip_x = true,
    });
    if (options.trigger) |draw| {
        value.field = id;
        _ = try component.row_begin(ctx, @src(), .{
            .width = .grow,
            .clip_x = true,
            .align_x = .center,
            .align_y = .center,
        });
        defer component.row_end(ctx);
        return draw(ctx, value);
    }
    {
        var value_tag: [tag_bytes_max]u8 = undefined;
        _ = try element_file.label(ctx, @src(), label, .{
            .tag = tag_with(&value_tag, field.tag, "value", null),
            .color = value.color,
            .mods = look.focus_mark(&ctx.metrics),
            .wrap = .none,
        });
        try component.spacer(ctx, @src(), .none);
    }
    const icon: command.Icon = .chevron_down;
    var chevron_tag: [tag_bytes_max]u8 = undefined;
    _ = try element_file.label(ctx, @src(), icon.glyph(), .{
        .tag = tag_with(&chevron_tag, field.tag, "chevron", null),
        .icon = icon,
        .icon_size = .medium,
        .color = if (field.disabled) .faint else .muted,
        .wrap = .none,
    });
}

fn draw_list(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *ListState,
    items: []const []const u8,
    rows: *Rows,
    filter_text: ?*text_input.TextBuffer,
    frame: *PickFrame,
) Error!void {
    const options = frame.options;
    // A compact custom trigger still needs space for the filter and the choices.
    var min_width = if (frame.options.trigger == null and !options.full_width)
        field_width(ctx, options)
    else
        @max(field_width(ctx, options), field_width(ctx, .{}));
    if (ctx.box_of(id)) |box| min_width = @max(min_width, box.width);
    const pad_x: f32 = @floatFromInt(ctx.metrics.space(.menu_hover_inset) * 2 +
        ctx.metrics.space(.sm) * 2);
    for (rows.slice()) |index| {
        min_width = @max(min_width, ctx.text_size(.ui, items[index]).width + pad_x);
    }
    if (ctx.metrics.unit == .pixel) {
        const max_w = @max(ctx.metrics.px(120, 16), ctx.metrics.size.width - ctx.metrics.px(16, 2));
        min_width = @min(min_width, max_w);
    }
    var tag_bytes: [tag_bytes_max]u8 = undefined;
    const card = try layer.Overlay.new()
        .layer(.menu)
        .placement(.below)
        .card(.{
            .tag = tag_with(&tag_bytes, options.tag, "list", null),
            .semantic = .menu,
            .direction = .column,
            .width_min = min_width,
            .padding = .menu_hover_inset,
            .gap = .menu_row_gap,
            .fill = .raised,
            .border = .thin,
            .border_color = .border,
            .radius = .round,
        })
        .begin(ctx, @src());
    defer layer.Overlay.end(ctx);
    state.card = card;
    const owner = if (filter_text != null) state.filter else id;
    // A press in the list keeps the focus where it is.
    if (ctx.target_of(card)) |target| {
        if (ctx.take_focus(target)) ctx.focus = owner;
    }
    if (filter_text) |buffer| {
        var filter_tag: [tag_bytes_max]u8 = undefined;
        var filter_placeholder = frame.options.search_placeholder;
        if (filter_placeholder.len == 0 and frame.selection == .multiple) {
            filter_placeholder = "Filter choices";
        }
        const result = try @import("../input.zig").new(.none).value(buffer)
            .tag(tag_with(&filter_tag, options.tag, "filter", null))
            .focus(if (state.focus_filter) true else null)
            .width(.grow)
            .placeholder(filter_placeholder)
            .show(ctx, @src());
        state.filter = result.id;
        state.focus_filter = false;
        if (result.changed) {
            rows.* = rows_of(items, buffer.text());
            state.highlight = rows.seek(frame.options, 0, .down) orelse 0;
        }
    }
    if (rows.count == 0 and frame.options.empty_label.len > 0) {
        try draw_empty(ctx, frame.options);
    } else {
        try draw_rows(ctx, src, id, state, items, rows, frame);
    }
    if (state.open and frame.options.footer_label.len > 0) {
        try draw_footer(ctx, id, state, frame);
    }
}

fn draw_empty(ctx: *Context, options: Options) Error!void {
    var tag_text: [tag_bytes_max]u8 = undefined;
    _ = try component.row_begin(ctx, @src(), .{
        .tag = tag_with(&tag_text, options.tag, "empty", null),
        .width = .grow,
        .semantic = .status,
        .padding = .sm,
        .align_y = .center,
    });
    defer component.row_end(ctx);
    _ = try element_file.label(ctx, @src(), options.empty_label, .{ .color = .muted });
}

fn draw_footer(ctx: *Context, id: Id, state: *ListState, frame: *PickFrame) Error!void {
    const src = @src();
    const field = frame.options;
    try component.divider(ctx, @src(), .{});
    _ = try component.row_begin(ctx, @src(), .{ .width = .grow, .align_x = .center });
    defer component.row_end(ctx);
    const footer = try ctx.make_id(src, .none);
    state.footer = footer;
    const hit = try element_file.interact(ctx, src, footer, .{ .tab_index = field.tab_index });
    var tag_text: [tag_bytes_max]u8 = undefined;
    if (try Button.draw(ctx, src, frame.options.footer_label, .{
        .tag = tag_with(&tag_text, field.tag, "footer", null),
        .size = .medium,
        .interaction = hit,
    })) {
        frame.result.footer_fired = true;
        close(ctx, state, id);
    }
}

const DisplayRow = union(enum) { item: u32, group: u32 };

const Display = struct {
    rows: [2 * items_max]DisplayRow = undefined,
    count: u32 = 0,
    highlight: u32 = 0,

    fn push(display: *Display, row: DisplayRow) void {
        assert(display.count < display.rows.len);
        display.rows[display.count] = row;
        display.count += 1;
    }
};

fn display_rows(rows: *const Rows, groups: []const ChoiceGroup, highlight: u32) Display {
    var display: Display = .{};
    var next_group: u32 = 0;
    for (rows.slice(), 0..) |index, row| {
        const previous = next_group;
        for (groups[next_group..]) |group| {
            if (group.first > index) break;
            next_group += 1;
        }
        if (next_group != previous) display.push(.{ .group = next_group - 1 });
        if (row == highlight) display.highlight = display.count;
        display.push(.{ .item = @intCast(row) });
    }
    return display;
}

fn draw_rows(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *ListState,
    items: []const []const u8,
    rows: *const Rows,
    frame: *PickFrame,
) Error!void {
    const height = ctx.metrics.line + 2 * @as(f32, @floatFromInt(ctx.metrics.space(.xs)));
    const display = display_rows(rows, frame.options.groups, state.highlight);
    var first: u32 = 0;
    var end = display.count;
    const scrolling = display.count > rows_visible_max;
    if (scrolling) {
        const window = try scroll.scroll_list_begin(ctx, @src(), display.count, .{
            .rows = rows_visible_max,
            .row_height = height,
            .gap = .menu_row_gap,
            .reveal = display.highlight,
        });
        first = window.first;
        end = window.end;
    }
    defer if (scrolling) scroll.scroll_list_end(ctx);
    assert(end <= display.count);
    for (display.rows[first..end]) |row| {
        switch (row) {
            .item => |index| try draw_row(ctx, src, state, items, rows, .{
                .field = id,
                .row = index,
                .height = height,
                .frame = frame,
            }),
            .group => |index| try draw_group(ctx, frame.options.groups[index], index, height),
        }
        if (!state.open) break;
    }
}

fn draw_group(ctx: *Context, group: ChoiceGroup, index: u32, height: f32) Error!void {
    _ = try component.row_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .grow,
        .height = .{ .fixed = height },
        .padding_x = .sm,
        .align_y = .center,
    });
    defer component.row_end(ctx);
    _ = try element_file.label(ctx, @src(), group.title, .{
        .role = .bold,
        .color = .muted,
        .wrap = .none,
    });
}

const RowPlace = struct {
    field: Id,
    row: u32,
    height: f32,
    frame: *PickFrame,
};

fn draw_row(
    ctx: *Context,
    src: SourceLocation,
    state: *ListState,
    items: []const []const u8,
    rows: *const Rows,
    place: RowPlace,
) Error!void {
    const row = place.row;
    const frame = place.frame;
    assert(row < rows.count);
    const index = rows.indices[row];
    const row_id = try ctx.make_id(src, .{ .number = index });
    const row_disabled = disabled_item(frame.options, index);
    var hovered = false;
    if (!row_disabled) {
        if (ctx.target_of(row_id)) |target| {
            // Rows take clicks, not focus. The filter stays ready for typing.
            if (element_file.clicked(ctx, src, target)) {
                state.highlight = row;
                pick(ctx, state, place.field, rows, frame);
            }
            hovered = ctx.hovered(target);
        }
    }
    const look = element_file.resolve(ctx, .menu_item, .xs, .{
        .disabled = row_disabled,
        .hover = hovered,
        .on = !row_disabled and row == state.highlight,
    });
    var tag_bytes: [tag_bytes_max]u8 = undefined;
    try element_file.styled_open(ctx, row_id, look, .{
        .tag = tag_with(&tag_bytes, frame.options.tag, "", index),
        .semantic = .menu_item,
        .accessible_label = items[index],
        .width = .grow,
        .height = .{ .fixed = place.height },
        .padding_x = .sm,
        .gap = .xs,
        .align_y = .center,
        .clip_x = true,
    });
    defer ctx.close();
    const color = if (row_disabled) .faint else look.text();
    _ = try element_file.label(ctx, @src(), items[index], .{ .color = color, .wrap = .none });
    if (frame.selection == .multiple and frame.selection.has(index)) {
        try component.spacer(ctx, @src(), .none);
        _ = try element_file.label(ctx, @src(), command.Icon.check.glyph(), .{
            .icon = .check,
            .icon_size = .small,
            .color = color,
        });
    }
}
