const std = @import("std");
const DataTable = @import("data_table.zig");
const lists = @import("../layout/List.zig");
const context = @import("ymui").context;
const event = @import("ymui").event;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const gpa = std.testing.allocator;

const ROWS: []const lists.Row = &.{
    .{ .tag = "a", .label = "A" },
    .{ .tag = "b", .label = "B", .disabled = true },
    .{ .tag = "c", .label = "C" },
    .{ .tag = "d", .label = "D" },
    .{ .tag = "e", .label = "E" },
};

const Screen = struct {
    state: DataTable.State = .{},
    request: ?DataTable.Sort = null,
    resized: ?u8 = null,
    active: ?u32 = null,
    applied: ?DataTable.Sort = null,
    filter: bool = false,
    filter_len: u32 = 0,
    filter_bytes: [16]u8 = undefined,
    disabled: bool = false,
    row_count: u32 = ROWS.len,
    more: bool = false,
    requests: u32 = 0,
    cell_mode: bool = false,
    movable: bool = false,
    reversed: bool = false,
    moved: ?DataTable.ColumnMove = null,
    active_cell: ?DataTable.Cell = null,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const pixels = ctx.metrics.unit == .pixel;
        var columns = [_]DataTable.Column{
            .{
                .heading = "Name",
                .sort_tag = "sort_name",
                .resize_tag = "resize_name",
                .move_tag = "move_name",
                .width = if (pixels) 100 else 10,
                .min_width = if (pixels) 44 else 5,
            },
            .{
                .heading = "Value",
                .sort_tag = "sort_value",
                .move_tag = "move_value",
                .sortable = false,
                .width = if (pixels) 80 else 8,
                .resizable = false,
            },
        };
        if (screen.reversed) std.mem.swap(DataTable.Column, &columns[0], &columns[1]);
        var buffer: @import("../controls/text_field.zig").TextBuffer = .{
            .bytes = &screen.filter_bytes,
            .len = screen.filter_len,
        };
        var frame: DataTable = undefined;
        const rows = ROWS[0..screen.row_count];
        try DataTable.data_table_begin(ctx, @src(), &frame, &columns, rows, &screen.state, .{
            .tag = "data_table",
            .visible_rows = 4,
            .sort = screen.applied,
            .filter = if (screen.filter) &buffer else null,
            .filter_tag = "filter",
            .disabled = screen.disabled,
            .has_more = screen.more,
            .selection_mode = if (screen.cell_mode) .cell else .rows,
            .movable_columns = screen.movable,
        });
        for (frame.first..frame.end) |index| {
            try frame.row_begin(ctx, rows, @intCast(index), &screen.state);
            defer frame.row_end(ctx);
            const label = ROWS[index].label;
            const name: @import("table.zig").CellOptions = .{
                .tag = if (index == 0) "cell_name" else "",
            };
            const value: @import("table.zig").CellOptions = .{
                .tag = if (index == 0) "cell_value" else "",
            };
            if (screen.reversed) {
                try frame.cell(ctx, "1", value);
                try frame.cell(ctx, label, name);
            } else {
                try frame.cell(ctx, label, name);
                try frame.cell(ctx, "1", value);
            }
        }
        const result = try frame.data_table_end(ctx);
        if (result.sort) |sort| screen.request = sort;
        if (result.resized) |index| screen.resized = index;
        if (result.activated) |index| screen.active = index;
        if (result.filter_changed) screen.filter_len = buffer.len;
        if (result.load_more) screen.requests += 1;
        if (result.activated_cell) |address| screen.active_cell = address;
        if (result.moved) |move| {
            screen.moved = move;
            screen.reversed = !screen.reversed;
            screen.state.move_column(move);
        }
    }
};

const Probe = struct {
    ctx: *context.Context,
    runner: Testing,
    screen: Screen = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .ctx = try .create(gpa, .{}), .runner = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.runner.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.runner.settle(probe.ctx, &probe.screen);
    }

    fn key(probe: *Probe, code: event.KeyCode, mods: event.Modifiers) !void {
        try probe.runner.press_key(code, mods);
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8, mods: event.Modifiers) !void {
        const point = probe.box(tag).center();
        try probe.pointer(point, .press, mods);
        try probe.pointer(point, .release, mods);
        try probe.settle();
    }

    fn pointer(
        probe: *Probe,
        point: metrics.Point,
        action: event.ButtonAction,
        mods: event.Modifiers,
    ) !void {
        try probe.runner.push(.{ .mouse = .{
            .button = .left,
            .position = point,
            .action = action,
            .mods = mods,
        } });
    }

    fn box(probe: *const Probe, tag: []const u8) metrics.Rect {
        return probe.ctx.box_of(probe.ctx.find_tag(tag).?).?;
    }
};

test "ymui data_table: cells align header and body; mouse and Enter request a sort" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    try probe.settle();
    try equal(10, probe.box("sort_value").x);
    try equal(10, probe.box("cell_value").x);
    try equal(1, probe.box("a").y);
    try expect(std.mem.find(u8, probe.runner.recorded(), "Name") != null);
    try probe.click("sort_value", .{});
    try equal(null, probe.screen.request);
    try probe.click("sort_name", .{});
    try equal(DataTable.Sort{ .column = 0, .direction = .ascending }, probe.screen.request.?);
    probe.screen.applied = probe.screen.request;
    try probe.settle();
    try expect(std.mem.find(u8, probe.runner.recorded(), "▴") != null);
    try probe.key(.enter, .{});
    try equal(DataTable.Sort{ .column = 0, .direction = .descending }, probe.screen.request.?);
}

test "ymui data_table: pixel columns resize to their clamp; the optional filter is editable" {
    var probe: Probe = try .init(.pixels(.{ .width = 300, .height = 200 }, 1));
    defer probe.deinit();
    probe.screen.filter = true;
    try probe.settle();
    try equal(metrics.Rect{ .x = 100, .width = 80, .height = 22 }, probe.box("sort_value"));
    try expect(probe.box("filter").y < probe.box("a").y);
    try expect(std.mem.find(u8, probe.runner.recorded(), "Filter rows") != null);
    const origin = probe.box("resize_name").center();
    try probe.pointer(origin, .press, .{});
    try probe.settle();
    const outside: metrics.Point = .{ .x = -40, .y = origin.y };
    try probe.runner.push(.{ .motion = .{ .position = outside, .button = .left } });
    try probe.settle();
    try equal(44, probe.screen.state.widths[0]);
    try equal(0, probe.screen.resized.?);
    try equal(44, probe.box("cell_value").x);
    try probe.pointer(outside, .release, .{});
    try probe.settle();
    try equal(null, probe.screen.request);
    try probe.click("filter", .{});
    try probe.runner.type_char('A');
    try probe.settle();
    try equal(1, probe.screen.filter_len);
}

test "ymui data_table: range, toggle, roving keys, and disabled rows" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    try probe.settle();
    try probe.click("b", .{});
    const selected = &probe.screen.state.selection;
    try equal(null, selected.cursor);
    try probe.click("a", .{});
    try probe.click("d", .{ .shift = true });
    try expect(selected.contains(0));
    try expect(!selected.contains(1));
    try expect(selected.contains(2));
    try expect(selected.contains(3));
    try probe.click("c", .{ .ctrl = true });
    try expect(!selected.contains(2));
    try probe.click("c", .{ .super = true });
    try expect(selected.contains(2));
    try probe.key(.down, .{ .super = true });
    try equal(3, selected.cursor.?);
    try probe.runner.type_char(' ');
    try probe.settle();
    try expect(!selected.contains(3));
    try probe.key(.enter, .{});
    try equal(3, probe.screen.active.?);
    try probe.key(.home, .{});
    try equal(0, selected.cursor.?);
    try probe.key(.down, .{ .shift = true });
    try equal(2, selected.cursor.?);
    try expect(selected.contains(0));
    try expect(selected.contains(2));
    try probe.key(.up, .{});
    try equal(0, selected.cursor.?);
    try probe.key(.page_down, .{});
    try equal(4, selected.cursor.?);
    try probe.key(.page_up, .{});
    try equal(0, selected.cursor.?);
    try probe.key(.end, .{});
    try equal(4, selected.cursor.?);
    probe.screen.disabled = true;
    try probe.settle();
    try probe.key(.home, .{});
    try equal(4, selected.cursor.?);
}

test "ymui data_table: select and activate a single cell with the pointer or keys" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    probe.screen.cell_mode = true;
    try probe.settle();
    try probe.click("cell_value", .{});
    const selected = &probe.screen.state.selected_cell;
    const first_value: DataTable.Cell = .{
        .row = @fromBackingInt(0),
        .column = @fromBackingInt(1),
    };
    try equal(first_value, selected.*.?);
    try equal(null, probe.screen.state.selection.cursor);
    try probe.click("b", .{});
    try equal(first_value, selected.*.?);
    // A click on a disabled row clears keyboard focus, but not the selected cell.
    try probe.click("cell_value", .{});
    try probe.key(.down, .{});
    try equal(2, @backingInt(selected.*.?.row));
    try equal(1, @backingInt(selected.*.?.column));
    try probe.key(.left, .{});
    try equal(0, @backingInt(selected.*.?.column));
    try probe.key(.enter, .{});
    try equal(selected.*, probe.screen.active_cell);
    try probe.key(.escape, .{});
    try equal(null, selected.*);
    probe.screen.disabled = true;
    try probe.settle();
    try probe.click("cell_name", .{});
    try equal(null, selected.*);
}

test "ymui data_table: drag requests a column move and preserves width and selected cell" {
    var probe: Probe = try .init(.pixels(.{ .width = 300, .height = 200 }, 1));
    defer probe.deinit();
    probe.screen.cell_mode = true;
    probe.screen.movable = true;
    probe.screen.state.widths[0] = 110;
    try probe.settle();
    try probe.click("cell_name", .{});
    const source = probe.box("move_name").center();
    const destination = probe.box("move_value").center();
    try probe.pointer(source, .press, .{});
    try probe.settle();
    try probe.pointer(source, .release, .{});
    try probe.settle();
    try equal(null, probe.screen.moved);
    try probe.pointer(source, .press, .{});
    try probe.settle();
    try probe.pointer(.{ .x = destination.x, .y = 100 }, .release, .{});
    try probe.settle();
    try equal(null, probe.screen.moved);
    try probe.pointer(source, .press, .{});
    try probe.settle();
    try probe.pointer(destination, .release, .{});
    try probe.settle();
    const move = probe.screen.moved.?;
    try equal(0, @backingInt(move.from));
    try equal(1, @backingInt(move.to));
    try equal(0, @backingInt(move.remap(@fromBackingInt(1))));
    try equal(80, probe.box("cell_name").x);
    try equal(110, probe.box("cell_name").width);
    try equal(1, @backingInt(probe.screen.state.selected_cell.?.column));
    try equal(null, probe.screen.request);
}

test "ymui wave8 data table: reaching the end requests one load per row count" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    probe.screen.more = true;
    try probe.settle();
    try equal(0, probe.screen.requests);
    try probe.key(.tab, .{});
    try probe.key(.end, .{});
    try equal(1, probe.screen.requests);
    try probe.settle();
    try equal(1, probe.screen.requests);

    probe.screen.row_count = 0;
    probe.screen.state.selection = .{};
    probe.screen.disabled = true;
    try probe.settle();
    try equal(1, probe.screen.requests);
    probe.screen.disabled = false;
    try probe.settle();
    try equal(2, probe.screen.requests);
    probe.screen.row_count = 2;
    try probe.settle();
    try equal(3, probe.screen.requests);
    probe.screen.more = false;
    try probe.settle();
    try equal(3, probe.screen.requests);
    probe.screen.more = true;
    try probe.settle();
    try equal(4, probe.screen.requests);
}
