//! A list of choices in a popover: headings, rules, marked rows, a detail column, actions at the
//! end of a row, and the loading, failed and empty states. The caller owns `open`. One Tab stop:
//! Up, Down, Home, End and typed letters move, Enter picks, Delete fires the first action of the
//! row, Escape and a press outside close. Use `Menu` for commands with shortcuts or submenus.

const std = @import("std");
const List = @import("../layout/List.zig");
const LoadingRow = @import("../content/loading_row.zig");
const EmptyState = @import("../content/empty_state.zig");
const Popover = @import("popover.zig");
const command = @import("ymui").command;
const component = @import("ymui").component;
const context = @import("ymui").context;
const cut_label = @import("../content/cut_label.zig");
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;

const Context = context.Context;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Error = List.Error;
pub const ITEMS_MAX = 256;
const ROW_SIZE: metrics.ControlSize = .medium;

pub const Kind = enum { choice, heading, rule };

pub const Item = struct {
    kind: Kind = .choice,
    label: []const u8 = "",
    /// Small muted text at the end of the row. The label is cut first.
    detail: []const u8 = "",
    tag: []const u8 = "",
    /// The row of the current value: a check mark, and the first cursor.
    checked: bool = false,
    icon: command.Icon = .none,
    disabled: bool = false,
    actions: []const List.Action = &.{},
};

/// The width of the card, within the frame.
pub const Width = enum {
    narrow,
    medium,
    wide,

    fn units(width: Width, measure: *const metrics.Metrics) f32 {
        return switch (width) {
            .narrow => measure.px(240, 30),
            .medium => measure.px(360, 42),
            .wide => measure.px(480, 60),
        };
    }
};

/// What the card shows when `items` is empty.
pub const State = union(enum) {
    empty: []const u8,
    loading: []const u8,
    failed: []const u8,
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    side: Popover.Side = .below,
    align_to: Popover.Align = .start,
    width: Width = .medium,
    /// The rows in view before the list scrolls.
    rows_max: u16 = 12,
    state: State = .{ .empty = "Nothing to choose" },
};

pub const Result = struct {
    /// The index of the picked item. The list closes.
    picked: ?u32 = null,
    /// An action of a row. The list stays open.
    action: ?struct { item: u32, index: u8 } = null,
    closed: ?Popover.CloseCause = null,
    /// The Retry button of a failed state. The list stays open.
    retry: bool = false,
};
const Cursor = struct {
    at: ?u32 = null,
    /// The last frame had items.
    listed: bool = false,
};

/// Draws the list while `open`. Call it also when closed: it then gives the focus back to
/// `anchor`, the control that opens the list.
pub fn show(
    ctx: *Context,
    src: SourceLocation,
    anchor: id_file.Id,
    open: *bool,
    items: []const Item,
    options: Options,
) Error!Result {
    assert(items.len <= ITEMS_MAX);
    assert(options.rows_max > 0);
    const row_height = ctx.metrics.control_height(ROW_SIZE);
    const gap = ctx.metrics.gap(.menu_row_gap);
    const edges: f32 =
        @floatFromInt(2 * element.box_padding(&ctx.metrics, .menu_hover_inset, .thin));
    const room = @floor((ctx.metrics.size.height - edges + gap) / (row_height + gap));
    const fit: u16 = @intFromFloat(std.math.clamp(room, 1, List.WINDOW_ROWS_MAX));
    const rows_shown: u16 = @intCast(@min(@max(items.len, 1), options.rows_max, fit));
    const count: f32 = @floatFromInt(rows_shown);
    // A state takes the default height of a popover: its text can wrap.
    const height: ?f32 =
        if (items.len == 0) null else count * row_height + (count - 1) * gap + edges;
    const card = try Popover.new()
        .key(options.key)
        .tag(options.tag)
        .side(options.side)
        .align_to(options.align_to)
        .width(options.width.units(&ctx.metrics))
        .height(height)
        .begin(ctx, src, anchor, open);
    const card_id = card.card orelse return .{ .closed = card.closed };
    const cursor = try ctx.state(Cursor, id_file.make(card_id, @src(), .none), 0, .{});
    // The items can come after the list opened, and they can go away while it is open.
    if (card.opened or !cursor.listed) cursor.at = first_cursor(items);
    cursor.listed = items.len > 0;
    var result: Result = if (items.len == 0)
        try draw_state(ctx, options.state)
    else
        try draw_items(ctx, items, &cursor.at, rows_shown, row_height);
    if (result.picked != null) {
        open.* = false;
        ctx.refresh(src);
    }
    card.end(ctx);
    result.closed = card.closed;
    return result;
}

fn first_cursor(items: []const Item) ?u32 {
    var first: ?u32 = null;
    for (items, 0..) |item, index| {
        if (item.kind != .choice or item.disabled) continue;
        if (item.checked) return @intCast(index);
        if (first == null) first = @intCast(index);
    }
    return first;
}

fn draw_state(ctx: *Context, state: State) Error!Result {
    switch (state) {
        .loading => |text| try LoadingRow.show(ctx, @src(), text, .{}),
        .empty => |text| _ = try EmptyState.new(text).variant(.compact).show(ctx, @src()),
        .failed => |text| return .{
            .retry = try EmptyState.failure(text).variant(.compact).show(ctx, @src()),
        },
    }
    return .{};
}

fn draw_items(
    ctx: *Context,
    items: []const Item,
    cursor: *?u32,
    rows_shown: u16,
    row_height: f32,
) Error!Result {
    var storage: [ITEMS_MAX]List.Row = undefined;
    const rows = storage[0..items.len];
    var marks = false;
    for (rows, items) |*row, item| {
        assert(item.kind == .rule or item.label.len > 0);
        marks = marks or item.checked or item.icon != .none;
        row.* = .{
            .label = item.label,
            .tag = item.tag,
            .disabled = item.disabled,
            .kind = if (item.kind == .choice) .item else .section,
            .actions = item.actions,
        };
    }
    var selection: List.Selection = .{};
    if (cursor.*) |index| {
        if (index < rows.len and rows[index].kind == .item) selection.select_only(index);
    }
    const options: List.Options = .{ .rows = rows_shown, .row_height = row_height };
    const window = try List.begin(ctx, @src(), rows, &selection, options);
    var result: Result = .{ .picked = window.result.activated };
    if (ctx.focus == window.id and take_delete(ctx)) {
        if (selection.cursor) |index| {
            const actions = rows[index].actions;
            if (actions.len > 0 and !actions[0].disabled)
                result.action = .{ .item = index, .index = 0 };
        }
    }
    for (window.first..window.end) |at| {
        const index: u32 = @intCast(at);
        const slot = try List.row_begin(ctx, &window, rows, index, &selection, options);
        switch (items[index].kind) {
            // The list draws the heading.
            .heading => {},
            .rule => try component.divider(ctx, @src(), .{}),
            .choice => {
                try draw_choice(ctx, items[index], marks, slot.color);
                try List.row_actions(ctx, rows[index], slot);
            },
        }
        List.row_end(ctx);
        if (slot.action) |action| {
            result.action = .{ .item = index, .index = action };
        } else if (slot.click != null) result.picked = index;
    }
    List.end(ctx);
    cursor.* = selection.cursor;
    return result;
}

fn draw_choice(ctx: *Context, item: Item, marks: bool, color: command.ColorToken) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .grow,
        .align_y = .center,
        .gap = .sm,
    });
    defer element.box_end(ctx);
    if (marks) {
        const icon: command.Icon = if (item.checked) .check else item.icon;
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = ctx.metrics.px(16, 2) },
            .align_x = .center,
        });
        defer element.box_end(ctx);
        if (icon != .none) _ = try element.label(ctx, @src(), icon.glyph(), .{
            .icon = icon,
            .color = color,
            .wrap = .none,
        });
    }
    try cut_label.show(ctx, @src(), item.label, .{ .color = color });
    if (item.detail.len > 0) _ = try element.label(ctx, @src(), item.detail, .{
        .role = .small,
        .color = if (item.disabled) .faint else .muted,
        .wrap = .none,
    });
}

fn take_delete(ctx: *Context) bool {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input| {
        if (input.handled or input.data != .key) continue;
        const key = input.data.key;
        if (key.code != .delete or !key.mods.is_none()) continue;
        ctx.handle(input, @src());
        return true;
    }
    return false;
}
