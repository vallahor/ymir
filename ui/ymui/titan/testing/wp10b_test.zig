//! Frame tests of the hover card, the combobox and the data grid through the harness: the
//! timers on the virtual clock, keyboard paths, roles, and no allocation in steady frames.

const std = @import("std");
const ymui = @import("ymui");
const core = @import("../core.zig");
const ds = @import("../ds.zig");
const parts = @import("../parts.zig");
const harness = @import("harness.zig");
const diagnostics = @import("diagnostics.zig");
const data_grid = @import("../containers/data_grid.zig");
const combobox = @import("../controls/combobox.zig");

const Ui = ds.With(ds.DefaultDesignSystem);
const Theme = Ui.Theme;

const HoverApp = struct {
    runtime: *core.Runtime,
    theme: *const Theme,
    last: Ui.HoverCard.Response = .closed,

    pub fn run(app: *HoverApp, ctx: *ymui.Context) parts.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ui.context(&frame, app.theme);
        app.last = try Ui.HoverCard.show(&cx, @src(), .{
            .label = "Author",
            .content = "Wrote the grid",
            .open_delay_ms = 400,
            .close_delay_ms = 200,
            .motion = .reduced,
        });
        _ = app.runtime.end_frame();
    }
};

fn move(
    h: *harness.TestHarness(HoverApp),
    app: *HoverApp,
    position: ymui.metrics.Point,
) !void {
    _ = try h.frame_with(app, &.{.{ .pointer_move = .{ .position = position } }});
}

test "titan: hover card opens after the delay, keeps open over the card, closes after it" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    var runtime: core.Runtime = try .init(failing.allocator(), .{});
    defer runtime.deinit(failing.allocator());
    const theme = try Theme.compile(&.{}, .{});
    var app: HoverApp = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(HoverApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    try std.testing.expectEqual(.closed, std.meta.activeTag(app.last));
    try std.testing.expectEqual(0, h.snapshot.count(.by_role(.dialog, "Author")));

    const trigger = (try h.find(.by_role(.link, "Author"), null)).center();
    try move(&h, &app, trigger);
    try std.testing.expectEqual(.opening, std.meta.activeTag(app.last));
    _ = try h.advance(&app, 399);
    try std.testing.expectEqual(.opening, std.meta.activeTag(app.last));
    _ = try h.advance(&app, 1);
    _ = try h.settle(&app);
    try std.testing.expectEqual(.open, std.meta.activeTag(app.last));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.dialog, "Author")));
    try std.testing.expectEqual(0, h.ctx.duplicate_ids);

    // An open, still card draws no frame and allocates nothing.
    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    var diag: diagnostics.Diagnostics = .{};
    try h.expect_idle(&app, 1000, &diag);
    try std.testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);

    // Pointer handoff: from the trigger onto the card, the card stays open.
    const card = (try h.find(.by_role(.dialog, "Author"), null)).center();
    try move(&h, &app, card);
    _ = try h.advance(&app, 500);
    try std.testing.expectEqual(.open, std.meta.activeTag(app.last));

    // Away from both: closing, then closed after the close delay.
    try move(&h, &app, .{ .x = 2000, .y = 2000 });
    try std.testing.expectEqual(.closing, std.meta.activeTag(app.last));
    _ = try h.advance(&app, 200);
    _ = try h.settle(&app);
    try std.testing.expectEqual(.closed, std.meta.activeTag(app.last));
    try std.testing.expectEqual(0, h.snapshot.count(.by_role(.dialog, "Author")));

    // Escape closes an open card at once.
    try move(&h, &app, trigger);
    _ = try h.advance(&app, 400);
    _ = try h.settle(&app);
    try std.testing.expectEqual(.open, std.meta.activeTag(app.last));
    _ = try h.key(&app, .escape, .none);
    try std.testing.expectEqual(.closed, std.meta.activeTag(app.last));
}

const fruits = [_][]const u8{ "Apple", "Apricot", "Banana", "Avocado", "Blueberry" };
const fruit_disabled = [_]bool{ false, true, false, false, false };

const ComboApp = struct {
    runtime: *core.Runtime,
    theme: *const Theme,
    last: Ui.Combobox.Response = .none,
    picked: ?u32 = null,

    pub fn run(app: *ComboApp, ctx: *ymui.Context) combobox.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ui.context(&frame, app.theme);
        app.last = try Ui.Combobox.show(&cx, @src(), .{
            .label = "Fruit",
            .options = &fruits,
            .disabled_options = &fruit_disabled,
        });
        switch (app.last) {
            .selected => |index| app.picked = index,
            else => {},
        }
        _ = app.runtime.end_frame();
    }
};

test "titan: combobox filters by prefix, skips disabled options, selects and dismisses" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    var runtime: core.Runtime = try .init(failing.allocator(), .{});
    defer runtime.deinit(failing.allocator());
    const theme = try Theme.compile(&.{}, .{});
    var app: ComboApp = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(ComboApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.text_field, "Fruit")));

    _ = try h.click(&app, .by_role(.text_field, "Fruit"));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.menu, "Fruit")));
    try std.testing.expectEqual(fruits.len, h.snapshot.count(.{ .role = .list_item }));
    _ = try h.key(&app, .escape, .none);
    try std.testing.expectEqual(0, h.snapshot.count(.by_role(.menu, "Fruit")));

    _ = try h.type_text(&app, "a");
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .list_item }));
    _ = try h.type_text(&app, "v");
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.list_item, "Avocado")));
    try std.testing.expectEqual(1, h.snapshot.count(.{ .role = .list_item }));
    _ = try h.key(&app, .backspace, .none);
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .list_item }));

    // Steady frames with the list open do not allocate.
    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    for (0..16) |_| _ = try h.frame(&app);
    try std.testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);

    // Matches "Apple", "Apricot" (disabled), "Avocado": Down skips the disabled one.
    _ = try h.key(&app, .down, .none);
    _ = try h.key(&app, .enter, .none);
    try std.testing.expectEqual(3, app.picked.?);
    try std.testing.expectEqual(0, h.snapshot.count(.by_role(.menu, "Fruit")));
    try std.testing.expectEqual(0, h.ctx.duplicate_ids);
}

const GRID_ROWS: u32 = 100_000;

const Cells = struct {
    buffers: [4][16]u8 = undefined,

    fn text(context: *const anyopaque, row: u32, column: u32) []const u8 {
        const cells: *Cells = @ptrCast(@alignCast(@constCast(context)));
        const buffer = &cells.buffers[column % 4];
        return std.mem.print(buffer, "r{d}c{d}", .{ row, column }) catch unreachable;
    }
};

const GridApp = struct {
    runtime: *core.Runtime,
    theme: *const Theme,
    cells: *Cells,
    last: Ui.DataGrid.Response = .none,
    responses: [8]Ui.DataGrid.Response = @splat(.none),
    response_count: u32 = 0,

    const columns = [_]data_grid.Column{
        .{ .title = "Name", .width = 120, .min_width = 60, .max_width = 200 },
        .{ .title = "Size", .width = 80 },
        .{ .title = "Kind", .width = 80 },
    };

    pub fn run(app: *GridApp, ctx: *ymui.Context) data_grid.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ui.context(&frame, app.theme);
        app.last = try Ui.DataGrid.show(&cx, @src(), .{
            .label = "Files",
            .columns = &columns,
            .row_count = GRID_ROWS,
            .cells = .{ .context = app.cells, .text = Cells.text },
            .row_height = 20,
            .viewport_height = 200,
            .overscan = 2,
        });
        if (app.last != .none and app.response_count < app.responses.len) {
            app.responses[app.response_count] = app.last;
            app.response_count += 1;
        }
        _ = app.runtime.end_frame();
    }

    fn take(app: *GridApp) ?Ui.DataGrid.Response {
        if (app.response_count == 0) return null;
        const first = app.responses[0];
        app.response_count = 0;
        return first;
    }
};

test "titan: data grid over 100000 rows draws only the window and does not allocate" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    var runtime: core.Runtime = try .init(failing.allocator(), .{});
    defer runtime.deinit(failing.allocator());
    const theme = try Theme.compile(&.{}, .{});
    var cells: Cells = .{};
    var app: GridApp = .{ .runtime = &runtime, .theme = &theme, .cells = &cells };
    var h: harness.TestHarness(GridApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);

    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.table, "Files")));
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .heading }));
    // 200 / 20 = 10 rows in view, 2 more of overscan: O(visible rows), not O(rows).
    try std.testing.expectEqual(12, h.snapshot.count(.{ .role = .row }));
    try std.testing.expectEqual(36, h.snapshot.count(.{ .role = .cell }));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.cell, "r0c0")));

    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    for (0..32) |_| _ = try h.frame(&app);
    try std.testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);

    // Sort cycles on header presses.
    const ascending: data_grid.SortState = .{ .column = 1, .direction = .asc };
    _ = try h.click(&app, .by_role(.heading, "Size"));
    try std.testing.expectEqual(ascending, app.take().?.sorted);
    _ = try h.click(&app, .by_role(.heading, "Size"));
    try std.testing.expectEqual(data_grid.SortDirection.desc, app.take().?.sorted.direction);
    _ = try h.click(&app, .by_role(.heading, "Size"));
    try std.testing.expectEqual(data_grid.SortState{}, app.take().?.sorted);

    // Reorder: Alt+Right on the focused "Size" header moves it after "Kind".
    _ = try h.key(&app, .right, .{ .alt = true });
    try std.testing.expectEqual(
        Ui.DataGrid.Reordered{ .from = 1, .to = 2 },
        app.take().?.reordered,
    );
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .heading }));
    try std.testing.expectEqual(0, h.ctx.duplicate_ids);

    // 2D navigation: a press on a row focuses the body; End, Ctrl+End and Enter.
    _ = try h.click(&app, .by_role(.cell, "r0c0"));
    try std.testing.expectEqual(0, app.take().?.selected);
    _ = try h.key(&app, .down, .none);
    _ = try h.key(&app, .end, .none);
    _ = try h.key(&app, .enter, .none);
    const activated: Ui.DataGrid.Activated = .{ .row = 1, .column = 1 };
    try std.testing.expectEqual(activated, app.take().?.activated);
    // A press on a cell of another column makes that column active, not column 0.
    _ = try h.click(&app, .by_role(.cell, "r2c2"));
    try std.testing.expectEqual(2, app.take().?.selected);
    _ = try h.key(&app, .enter, .none);
    const clicked: Ui.DataGrid.Activated = .{ .row = 2, .column = 2 };
    try std.testing.expectEqual(clicked, app.take().?.activated);
    _ = try h.key(&app, .end, .{ .ctrl = true });
    _ = try h.key(&app, .enter, .none);
    try std.testing.expectEqual(GRID_ROWS - 1, app.take().?.activated.row);
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.cell, "r99999c0")));
    try std.testing.expectEqual(0, h.snapshot.count(.by_role(.cell, "r0c0")));
    try std.testing.expect(h.snapshot.count(.{ .role = .row }) <= 12);
    try std.testing.expectEqual(0, h.ctx.duplicate_ids);
}

/// Presses the right edge of the "Name" header, drags it by `dx`, and releases it.
fn drag_name_edge(h: *harness.TestHarness(GridApp), app: *GridApp, dx: f32) !void {
    const name = try h.find(.by_role(.heading, "Name"), null);
    const y = name.center().y;
    const edge: ymui.metrics.Point = .{ .x = name.rect.x + name.rect.width + 2, .y = y };
    const end: ymui.metrics.Point = .{ .x = edge.x + dx, .y = y };
    _ = try h.frame_with(app, &.{
        .{ .pointer_move = .{ .position = edge } },
        .{ .pointer_press = .{ .position = edge } },
    });
    _ = try h.frame_with(app, &.{.{ .pointer_move = .{ .position = end, .button = .left } }});
    _ = try h.frame_with(app, &.{.{ .pointer_move = .{ .position = end, .button = .left } }});
    _ = try h.frame_with(app, &.{.{ .pointer_release = .{ .position = end } }});
    _ = try h.settle(app);
}

/// The widest width of the resize responses of column 0.
fn widest_resize(app: *const GridApp) !f32 {
    var widest: f32 = 0;
    for (app.responses[0..app.response_count]) |response| switch (response) {
        .resized => |event| {
            try std.testing.expectEqual(0, event.column);
            widest = @max(widest, event.width);
        },
        else => {},
    };
    return widest;
}

test "titan: data grid resize drag clamps to the column limits" {
    const gpa = std.testing.allocator;
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const theme = try Theme.compile(&.{}, .{});
    var cells: Cells = .{};
    var app: GridApp = .{ .runtime = &runtime, .theme = &theme, .cells = &cells };
    var h: harness.TestHarness(GridApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);

    try drag_name_edge(&h, &app, 400);
    try std.testing.expectEqual(200, try widest_resize(&app));
    const resized = try h.find(.by_role(.heading, "Name"), null);
    try std.testing.expectEqual(200, resized.rect.width);
}

test "titan: data grid resize drag to the left narrows the column by the drag offset" {
    const gpa = std.testing.allocator;
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const theme = try Theme.compile(&.{}, .{});
    var cells: Cells = .{};
    var app: GridApp = .{ .runtime = &runtime, .theme = &theme, .cells = &cells };
    var h: harness.TestHarness(GridApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);

    // 120 wide, 30 to the left: 90, inside the 60..200 limits; no frame grows it first.
    try drag_name_edge(&h, &app, -30);
    try std.testing.expectEqual(90, try widest_resize(&app));
    const resized = try h.find(.by_role(.heading, "Name"), null);
    try std.testing.expectEqual(90, resized.rect.width);
    try std.testing.expectEqual(0, h.ctx.duplicate_ids);
}
