//! A select and a combobox: a field with the `.input` look that shows the chosen item and a
//! chevron, and opens a list of the items in a `.menu` layer below it. Enter, Space, Down or a
//! click opens the list. In the list, Up, Down, Home and End move the highlight, a letter jumps
//! to the next item that starts with it, Enter picks and closes, and Escape or a click outside
//! closes; the focus goes back to the field. A combobox adds a filter input at the top of the
//! list: it holds the focus, and only the items that match the filter show.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const component = @import("component.zig");
const layer = @import("layer.zig");
const scroll = @import("scroll.zig");
const text_input = @import("text_input.zig");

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

pub const SelectOptions = struct {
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
    invalid: bool = false,
};

pub const ComboboxOptions = SelectOptions;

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
};

/// The rows that show: at most `items_max` item indices, in item order.
const Rows = struct {
    indices: [items_max]u32 = undefined,
    count: u32 = 0,

    fn slice(rows: *const Rows) []const u32 {
        return rows.indices[0..rows.count];
    }

    /// The row of item `index`, or null when it does not show.
    fn row_of(rows: *const Rows, index: u32) ?u32 {
        for (rows.slice(), 0..) |item, row| {
            if (item == index) return @intCast(row);
        }
        return null;
    }
};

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
        const lower = std.ascii.toLower(wanted);
        while (at < item.len and std.ascii.toLower(item[at]) != lower) at += 1;
        if (at == item.len) return false;
        at += 1;
    }
    assert(at <= item.len);
    return true;
}

/// The next row after `from` whose item starts with `letter` (ASCII case ignored), wrapping.
pub fn type_ahead(items: []const []const u8, rows: []const u32, from: u32, letter: u8) ?u32 {
    assert(rows.len <= items_max);
    const count: u32 = @intCast(rows.len);
    if (count == 0) return null;
    const lower = std.ascii.toLower(letter);
    for (1..count + 1) |offset_usize| {
        const offset: u32 = @intCast(offset_usize);
        const row = (from + offset) % count;
        const item = items[rows[row]];
        if (item.len > 0 and std.ascii.toLower(item[0]) == lower) return row;
    }
    return null;
}

/// A select over `items`. True when `selected` changed. A `selected` out of range shows the
/// placeholder.
pub fn select(
    ctx: *Context,
    src: SourceLocation,
    selected: *u32,
    items: []const []const u8,
    options: SelectOptions,
) Error!bool {
    return pick_list(ctx, src, selected, items, null, options);
}

/// A select with a filter input at the top of its open list. The filter keeps the items that
/// match it (see `matches`), in their order; Enter picks the highlighted match.
pub fn combobox(
    ctx: *Context,
    src: SourceLocation,
    selected: *u32,
    items: []const []const u8,
    filter: *text_input.TextBuffer,
    options: ComboboxOptions,
) Error!bool {
    return pick_list(ctx, src, selected, items, filter, options);
}

fn tag_with(
    buffer: *[tag_bytes_max]u8,
    tag: []const u8,
    suffix: []const u8,
    number: ?u32,
) []const u8 {
    if (tag.len == 0) return "";
    // A tag that does not fit gets no suffix tag: tests use short tags.
    if (number) |n| return std.mem.print(buffer, "{s}.{d}", .{ tag, n }) catch "";
    return std.mem.print(buffer, "{s}.{s}", .{ tag, suffix }) catch "";
}

fn pick_list(
    ctx: *Context,
    src: SourceLocation,
    selected: *u32,
    items: []const []const u8,
    filter: ?*text_input.TextBuffer,
    options: SelectOptions,
) Error!bool {
    assert(items.len <= std.math.maxInt(u32));
    const before = selected.*;
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(ListState, id, 0, .{});
    if (options.disabled) state.open = false;
    const owner = if (filter != null) state.filter else id;
    // The focus went elsewhere (Tab, another element): the list closes.
    if (state.open and !state.focus_filter and ctx.focus != id and ctx.focus != owner) {
        state.open = false;
    }
    var rows = rows_of(items, if (filter) |buffer| buffer.text() else "");
    if (state.open) {
        state.highlight = @min(state.highlight, rows.count -| 1);
        list_events(ctx, src, id, state, owner, items, &rows, filter != null, selected);
    }
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    var opens = false;
    if (state.open) {
        if (hit.clicked) close(ctx, state, id);
    } else if (!options.disabled) {
        opens = hit.fired() or (hit.focused and take_down(ctx, src));
    }
    if (opens) {
        if (filter) |buffer| buffer.set("") catch unreachable; // An empty text always fits.
        rows = rows_of(items, "");
        state.open = true;
        state.highlight = rows.row_of(selected.*) orelse 0;
        state.focus_filter = filter != null;
        ctx.refresh(@src());
    }
    try draw_field(ctx, id, hit, selected.*, items, options, state.open);
    if (state.open) {
        try draw_list(ctx, src, id, state, items, &rows, filter, selected, options);
    }
    ctx.close();
    return selected.* != before;
}

/// Down on a focused, closed field: it opens the list.
fn take_down(ctx: *Context, src: SourceLocation) bool {
    var taken = false;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none() or key.code != .down) continue;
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

fn pick(ctx: *Context, state: *ListState, id: Id, rows: *const Rows, selected: *u32) void {
    if (rows.count > 0) selected.* = rows.indices[state.highlight];
    close(ctx, state, id);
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
    selected: *u32,
) void {
    for (ctx.frame_events()) |*event| {
        if (!state.open) break;
        switch (event.data) {
            .key => |key| {
                if (event.handled) continue;
                if (ctx.focus != owner and !state.focus_filter) continue;
                if (key.mods.ctrl or key.mods.alt or key.mods.super) continue;
                const last = rows.count -| 1;
                switch (key.code) {
                    .up => state.highlight -|= 1,
                    .down => state.highlight = @min(state.highlight + 1, last),
                    .home => state.highlight = 0,
                    .end => state.highlight = last,
                    .enter => pick(ctx, state, id, rows, selected),
                    .escape => close(ctx, state, id),
                    .codepoint => {
                        // In a combobox the letters go to the filter.
                        if (filtered) continue;
                        if (key.codepoint == ' ') {
                            pick(ctx, state, id, rows, selected);
                        } else if (key.codepoint < 0x80) {
                            const letter: u8 = @intCast(key.codepoint);
                            const row = type_ahead(items, rows.slice(), state.highlight, letter);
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

fn field_width(ctx: *const Context, options: SelectOptions) f32 {
    if (options.width) |width| {
        assert(width > 0);
        return width;
    }
    return switch (ctx.metrics.unit) {
        .pixel => WIDTH_PIXELS * ctx.metrics.line / 20,
        .cell => WIDTH_CELLS,
    };
}

fn draw_field(
    ctx: *Context,
    id: Id,
    hit: element.Interaction,
    selected: u32,
    items: []const []const u8,
    options: SelectOptions,
    open: bool,
) Error!void {
    const pixel = ctx.metrics.unit == .pixel;
    var states = hit.states(open, options.disabled);
    states.invalid = options.invalid;
    var look = element.resolve(ctx, .input, .sm, states);
    // A one-line terminal field has no rows for a frame; the focus fill marks it.
    if (!pixel) look.border = .none;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .choice,
        .accessible_label = options.accessible_label,
        .width = .{ .fixed = field_width(ctx, options) },
        .height = if (pixel) .{ .fixed = FIELD_HEIGHT_PIXELS * ctx.metrics.line / 20 } else .fit,
        .padding_x = .sm,
        .gap = .sm,
        .align_y = .center,
        .overlay_border = pixel,
        .clip_x = true,
    });
    const chosen = selected < items.len;
    _ = try element.label(ctx, @src(), if (chosen) items[selected] else options.placeholder, .{
        .color = if (options.disabled) .faint else if (chosen) look.text() else .muted,
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
    try component.spacer(ctx, @src(), .none);
    const icon: command.Icon = .chevron_down;
    _ = try element.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .icon_size = .small,
        .color = if (options.disabled) .faint else .muted,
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
    filter: ?*text_input.TextBuffer,
    selected: *u32,
    options: SelectOptions,
) Error!void {
    var tag_bytes: [tag_bytes_max]u8 = undefined;
    const card = try layer.layer_begin(ctx, @src(), .{
        .layer = .menu,
        .placement = .below,
        .card = .{
            .tag = tag_with(&tag_bytes, options.tag, "list", null),
            .semantic = .menu,
            .direction = .column,
            .width_min = field_width(ctx, options),
            .padding = .xs,
            .gap = .xs,
            .fill = .raised,
            .border = .thin,
            .border_color = .border,
            .radius = .round,
        },
    });
    defer layer.layer_end(ctx);
    state.card = card;
    const owner = if (filter != null) state.filter else id;
    // A press in the list keeps the focus where it is.
    if (ctx.target_of(card)) |target| {
        if (ctx.take_focus(target)) ctx.focus = owner;
    }
    if (filter) |buffer| {
        var filter_tag: [tag_bytes_max]u8 = undefined;
        const result = try text_input.text_input(ctx, @src(), buffer, .{
            .tag = tag_with(&filter_tag, options.tag, "filter", null),
            .focus = if (state.focus_filter) true else null,
            .width = .grow,
        });
        state.filter = result.id;
        state.focus_filter = false;
        if (result.changed) {
            rows.* = rows_of(items, buffer.text());
            state.highlight = 0;
        }
    }
    state.highlight = @min(state.highlight, rows.count -| 1);
    const row_height = ctx.metrics.line + 2 * @as(f32, @floatFromInt(ctx.metrics.space(.xs)));
    if (rows.count > rows_visible_max) {
        const window = try scroll.scroll_list_begin(ctx, @src(), rows.count, .{
            .rows = rows_visible_max,
            .row_height = row_height,
            .reveal = state.highlight,
        });
        assert(window.end <= rows.count);
        for (window.first..window.end) |row| {
            try draw_row(ctx, src, id, state, items, rows, .{
                .row = @intCast(row),
                .height = row_height,
                .selected = selected,
                .options = options,
            });
            if (!state.open) break;
        }
        scroll.scroll_list_end(ctx);
    } else {
        for (0..rows.count) |row| {
            try draw_row(ctx, src, id, state, items, rows, .{
                .row = @intCast(row),
                .height = row_height,
                .selected = selected,
                .options = options,
            });
            if (!state.open) break;
        }
    }
}

/// One row to draw, and the values the row passes on.
const RowPlace = struct {
    row: u32,
    height: f32,
    selected: *u32,
    options: SelectOptions,
};

fn draw_row(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *ListState,
    items: []const []const u8,
    rows: *const Rows,
    place: RowPlace,
) Error!void {
    const row = place.row;
    const row_height = place.height;
    const selected = place.selected;
    const options = place.options;
    assert(row < rows.count);
    const index = rows.indices[row];
    const row_id = try ctx.make_id(src, .{ .number = index });
    var hovered = false;
    if (ctx.target_of(row_id)) |target| {
        // Rows take clicks, not the focus: it stays on the field or the filter.
        if (element.clicked(ctx, src, target)) {
            state.highlight = row;
            pick(ctx, state, id, rows, selected);
        }
        hovered = ctx.hovered(target);
    }
    const look = element.resolve(ctx, .menu_item, .xs, .{
        .hover = hovered,
        .on = row == state.highlight,
    });
    var tag_bytes: [tag_bytes_max]u8 = undefined;
    try element.styled_open(ctx, row_id, look, .{
        .tag = tag_with(&tag_bytes, options.tag, "", index),
        .semantic = .menu_item,
        .accessible_label = items[index],
        .width = .grow,
        .height = .{ .fixed = row_height },
        .padding_x = .sm,
        .align_y = .center,
        .clip_x = true,
    });
    _ = try element.label(ctx, @src(), items[index], .{ .color = look.text(), .wrap = .none });
    ctx.close();
}
