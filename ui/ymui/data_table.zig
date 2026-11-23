//! A table with caller-owned column widths, sort order, filters and selection.
const std = @import("std");
const context = @import("context.zig");
const command = @import("command.zig");
const element = @import("element.zig");
const event = @import("event.zig");
const id_file = @import("id.zig");
const lists = @import("list.zig");
const input = @import("text_input.zig");
const Table = @import("table.zig");
const Context = context.Context;
const Error = context.Error;
const DataTable = @This();
const assert = std.debug.assert;

pub const Column = struct {
    heading: []const u8,
    sort_tag: []const u8 = "",
    resize_tag: []const u8 = "",
    /// Sizes are in the frame unit. Zero uses the control's default.
    width: f32 = 0,
    min_width: f32 = 0,
    sortable: bool = true,
    resizable: bool = true,
    alignment: Table.Alignment = .left,
};

pub const Direction = enum { ascending, descending };
pub const Sort = struct { column: u8, direction: Direction };
pub const State = struct {
    /// Zero uses the column configuration. Remap these if columns change order.
    widths: [Table.COLUMNS_MAX]f32 = @splat(0),
    selection: lists.Selection = .{},
    /// Reset when changing the data source or retrying a failed request.
    requested_count: ?u32 = null,
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    visible_rows: u16 = 6,
    row_height: ?f32 = null,
    /// The order in force. The caller applies (or ignores) each new sort request.
    sort: ?Sort = null,
    filter: ?*input.TextBuffer = null,
    filter_tag: []const u8 = "",
    /// While more rows are available, request once per count at the end of the window.
    has_more: bool = false,
};

pub const Result = struct {
    sort: ?Sort = null,
    resized: ?u8 = null,
    filter_changed: bool = false,
    selection_changed: bool = false,
    activated: ?u32 = null,
    load_more: bool = false,
};

const Grab = struct { x: f32 = 0, width: f32 = 0 };

first: u32,
end: u32,
result: Result,
body: Table,
layout_columns: [Table.COLUMNS_MAX]Table.Column,
id: id_file.Id,

/// Use an address-stable frame until `data_table_end`. The caller draws only `[first, end)`.
pub fn data_table_begin(
    ctx: *Context,
    src: std.lang.SourceLocation,
    frame: *DataTable,
    columns: []const Column,
    rows: []const lists.Row,
    state: *State,
    options: Options,
) Error!void {
    assert(rows.len <= lists.ROWS_MAX);
    assert(columns.len > 0);
    assert(columns.len <= Table.COLUMNS_MAX);
    frame.result = .{};
    const id = try ctx.make_id(src, options.key);
    // Unlike a row click, the body cannot take focus from a filter or sortable header.
    const inert: context.TabHit = .{};
    const hit = if (options.disabled) inert else try ctx.tab_stop(id, .field, options.tab_index);
    frame.id = id;
    if (hit.focused) read_keys(ctx, rows, state, frame, options.visible_rows);
    const height = options.row_height orelse ctx.metrics.control_height(.default);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .width = options.width,
        .direction = .column,
        .clip_x = true,
        .border = if (hit.ring and ctx.metrics.unit == .pixel) .focus else .none,
        .border_color = .focus,
        .overlay_border = true,
    });
    errdefer ctx.close();
    const width = try frame.draw_columns(ctx, columns, state, options, height);
    if (options.filter) |filter| {
        const edited = try input.text_input(ctx, @src(), filter, .{
            .tag = options.filter_tag,
            .accessible_label = "Filter rows",
            .placeholder = "Filter rows",
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        });
        frame.result.filter_changed = edited.changed;
    }
    const count: u32 = @intCast(rows.len);
    const cursor = state.selection.cursor orelse count;
    frame.body = try Table.table_begin(ctx, @src(), frame.layout_columns[0..columns.len], count, .{
        .width = width,
        .row_height = height,
        .head = false,
        .variant = .borderless,
        .disabled = options.disabled,
        .visible_rows = options.visible_rows,
        .selected = if (cursor < count) cursor else null,
    });
    frame.first = frame.body.first;
    frame.end = frame.body.end;
    if (!options.has_more) {
        state.requested_count = null;
    } else if (!options.disabled and frame.end == count and state.requested_count != count) {
        state.requested_count = count;
        frame.result.load_more = true;
    }
}

fn draw_columns(
    frame: *DataTable,
    ctx: *Context,
    columns: []const Column,
    state: *State,
    options: Options,
    height: f32,
) Error!f32 {
    _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = height } });
    defer ctx.close();
    const cells = ctx.metrics.unit == .cell;
    var total: f32 = 0;
    for (columns, 0..) |column, index| {
        assert(std.math.isFinite(column.width) and column.width >= 0);
        assert(std.math.isFinite(column.min_width) and column.min_width >= 0);
        const saved_width = state.widths[index];
        assert(std.math.isFinite(saved_width) and saved_width >= 0);
        const minimum = if (column.min_width > 0) column.min_width else if (cells) 4 else height;
        const configured = if (column.width > 0) column.width else if (cells) 16 else 6 * height;
        const current = @max(minimum, if (saved_width > 0) saved_width else configured);
        const handle = try ctx.make_id(@src(), .{ .number = index });
        const resized = try resize(ctx, handle, current, minimum, options, column);
        if (resized != current) {
            state.widths[index] = resized;
            frame.result.resized = @intCast(index);
        }
        frame.layout_columns[index] = .{
            .width = .{ .fixed = resized },
            .alignment = column.alignment,
        };
        total += resized;
        const result = try draw_header(ctx, column, .{
            .handle = handle,
            .width = resized,
            .index = @intCast(index),
            .height = height,
            .options = options,
        });
        if (result) |sort| frame.result.sort = sort;
    }
    return total;
}

fn resize(
    ctx: *Context,
    handle: id_file.Id,
    width: f32,
    minimum: f32,
    options: Options,
    column: Column,
) Error!f32 {
    if (options.disabled or !column.resizable) {
        if (ctx.capture == handle) ctx.capture_release(handle);
        return width;
    }
    const target = ctx.target_of(handle) orelse return width;
    var result = width;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input_event| {
        if (ctx.match(input_event, target, @src()) != .yes) continue;
        switch (input_event.data) {
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                if (mouse.action == .press) {
                    if (!std.math.isFinite(mouse.position.x)) continue;
                    const grab = try ctx.state(Grab, handle, 0, .{});
                    grab.* = .{ .x = mouse.position.x, .width = result };
                    ctx.capture_set(handle);
                } else {
                    if (ctx.capture != handle) continue;
                    result = try drag_width(ctx, handle, result, mouse.position.x, minimum);
                    ctx.capture_release(handle);
                }
            },
            .motion => |motion| {
                if (ctx.capture != handle) continue;
                result = try drag_width(ctx, handle, result, motion.position.x, minimum);
            },
            else => continue,
        }
        ctx.handle(input_event, @src());
    }
    if (result != width) ctx.refresh(@src());
    return result;
}

fn drag_width(ctx: *Context, id: id_file.Id, width: f32, x: f32, minimum: f32) Error!f32 {
    if (!std.math.isFinite(x)) return width;
    const grab = try ctx.state(Grab, id, 0, .{});
    const limit = @max(grab.width, @max(minimum, 4 * ctx.metrics.size.width));
    return std.math.clamp(grab.width + (x - grab.x), minimum, limit);
}

const Header = struct {
    handle: id_file.Id,
    width: f32,
    height: f32,
    index: u8,
    options: Options,
};

fn draw_header(ctx: *Context, column: Column, header: Header) Error!?Sort {
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = header.index },
        .width = .{ .fixed = header.width },
        .height = .{ .fixed = header.height },
        .clip_x = true,
    });
    defer ctx.close();
    const sort_id = try ctx.make_id(@src(), .none);
    const disabled = header.options.disabled;
    const inert: element.Interaction = .{ .id = sort_id };
    const hit = if (disabled or !column.sortable) inert else try sort_hit(ctx, sort_id, header);
    const direction: ?Direction = if (header.options.sort) |sort|
        (if (sort.column == header.index) sort.direction else null)
    else
        null;
    const look = element.resolve(ctx, .table_header, .sm, hit.states(false, disabled));
    try element.styled_open(ctx, sort_id, look, .{
        .tag = column.sort_tag,
        .semantic = if (column.sortable) .button else .cell,
        .accessible_label = column.heading,
        .width = .grow,
        .height = .grow,
        .align_y = .center,
        .clip_x = true,
        .overlay_border = true,
        .padding_x = if (header.width >= 4 * ctx.metrics.gap(.sm)) .sm else .none,
        .gap = .xs,
    });
    {
        defer ctx.close();
        if (direction) |order| {
            const icon: command.Icon = if (order == .ascending) .chevron_up else .chevron_down;
            _ = try element.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .accent });
        }
        _ = try element.label(ctx, @src(), column.heading, .{
            .role = .bold,
            .color = look.text(),
            .wrap = .none,
        });
    }
    if (column.resizable) try draw_handle(ctx, column, header);
    if (!hit.fired()) return null;
    ctx.refresh(@src());
    return .{ .column = header.index, .direction = if (direction == .ascending)
        .descending
    else
        .ascending };
}

fn sort_hit(ctx: *Context, id: id_file.Id, header: Header) Error!element.Interaction {
    const tab = try ctx.tab_stop(id, .stop, header.options.tab_index);
    var hit: element.Interaction = .{
        .id = id,
        .focused = tab.focused,
        .ring = tab.ring,
        .activated = tab.activated,
    };
    const target = ctx.target_of(id) orelse return hit;
    if (ctx.take_focus(target)) {
        hit.focused = true;
        hit.ring = false;
    }
    hit.hovered = ctx.hovered(target);
    hit.clicked = lists.row_click(ctx, target) != null;
    hit.pressed = ctx.capture == id and ctx.pointer_down;
    return hit;
}

fn draw_handle(ctx: *Context, column: Column, header: Header) Error!void {
    const cells = ctx.metrics.unit == .cell;
    const width = @min(header.width, if (cells) 1 else @max(1, ctx.metrics.gap(.sm)));
    try element.box_open(ctx, header.handle, .{
        .tag = column.resize_tag,
        .width = .{ .fixed = width },
        .height = .grow,
        .align_x = .center,
        .fill = if (ctx.capture == header.handle) .selection else .surface,
    });
    defer ctx.close();
    if (cells) {
        _ = try element.label(ctx, @src(), "│", .{ .color = .border });
    } else {
        const line: f32 = @floatFromInt(ctx.metrics.border(.hairline));
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = line },
            .height = .grow,
            .fill = .border,
        });
        ctx.close();
    }
}

fn read_keys(
    ctx: *Context,
    rows: []const lists.Row,
    state: *State,
    frame: *DataTable,
    page: u16,
) void {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input_event| {
        if (input_event.handled or input_event.data != .key) continue;
        const key = input_event.data.key;
        if (key.mods.alt) continue;
        const cursor = if (state.selection.cursor) |at| valid: {
            if (at >= rows.len or rows[at].disabled or rows[at].kind != .item) break :valid null;
            break :valid at;
        } else null;
        switch (key.code) {
            .up, .down, .home, .end, .page_up, .page_down => {
                if (lists.navigation_target(rows, cursor, key.code, page)) |index| {
                    if ((key.mods.ctrl or key.mods.super) and !key.mods.shift) {
                        state.selection.cursor = index;
                    } else {
                        pick(frame, state, rows, index, key.mods);
                    }
                }
            },
            .enter => {
                if (!key.mods.is_none()) continue;
                frame.result.activated = cursor;
            },
            .codepoint => {
                if (key.codepoint != ' ') continue;
                if (cursor) |index| pick(frame, state, rows, index, if (key.mods.shift)
                    key.mods
                else
                    .{ .ctrl = true });
            },
            else => continue,
        }
        ctx.handle(input_event, @src());
    }
}

fn pick(
    frame: *DataTable,
    state: *State,
    rows: []const lists.Row,
    index: u32,
    mods: event.Modifiers,
) void {
    const changed = state.selection.pick(rows, index, .multiple, mods);
    frame.result.selection_changed = frame.result.selection_changed or changed;
}

/// Open the next visible body row. Supply its cells, then call `row_end`.
pub fn row_begin(
    frame: *DataTable,
    ctx: *Context,
    rows: []const lists.Row,
    index: u32,
    state: *State,
) Error!void {
    assert(index < rows.len);
    const row = rows[index];
    const disabled = frame.body.options.disabled;
    const row_disabled = row.disabled or row.kind != .item;
    frame.body.options.disabled = disabled or row_disabled;
    frame.body.options.selected = if (state.selection.contains(index)) index else null;
    defer frame.body.options.disabled = disabled;
    const scope = ctx.scope.items.len;
    _ = try frame.body.row(ctx, .{ .body = index }, .{ .tag = row.tag });
    errdefer frame.body.row_end(ctx);
    const row_id = ctx.scope.items[scope];
    if (!disabled and !row_disabled) if (ctx.target_of(row_id)) |target| {
        if (ctx.take_focus(target)) {
            ctx.focus = frame.id;
            ctx.refresh(@src());
        }
        if (lists.row_click(ctx, target)) |click| {
            pick(frame, state, rows, index, click.mods);
            ctx.refresh(@src());
        }
    };
    if ((disabled or row_disabled) and ctx.capture == row_id) ctx.capture_release(row_id);
}

pub fn cell(
    frame: *DataTable,
    ctx: *Context,
    text: []const u8,
    options: Table.CellOptions,
) Error!void {
    try frame.body.cell(ctx, text, options);
}

pub fn row_end(frame: *DataTable, ctx: *Context) void {
    frame.body.row_end(ctx);
}

pub fn data_table_end(frame: *DataTable, ctx: *Context) Error!Result {
    defer ctx.close();
    try frame.body.table_end(ctx);
    return frame.result;
}

test {
    _ = @import("data_table_test.zig");
}
