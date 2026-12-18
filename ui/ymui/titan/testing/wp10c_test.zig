//! WP10c harness tests: the dock (tab drag between areas, split, zoom, saved layout) drawn
//! through the default design system, with no allocation in steady frames.

const std = @import("std");
const ymui = @import("ymui");
const ds = @import("../ds.zig");
const core = @import("../core.zig");
const harness = @import("harness.zig");
const query = @import("query.zig");
const dock = @import("../shell/dock.zig");

const Ui = ds.With(ds.DefaultDesignSystem);
const Point = ymui.metrics.Point;

const DockApp = struct {
    runtime: *core.Runtime,
    theme: *const Ui.Theme,
    state: dock.DockState,
    last: Ui.Dock.Response = .none,

    const titles = [_][]const u8{ "", "Files", "Editor", "Terminal" };

    fn title(context: *const anyopaque, id: dock.PanelId) []const u8 {
        _ = context;
        return titles[id.value()];
    }

    pub fn run(app: *DockApp, ctx: *ymui.Context) dock.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ui.context(&frame, app.theme);
        const response = try Ui.Dock.show(&cx, @src(), .{
            .label = "Workspace",
            .state = &app.state,
            .panels = .{ .context = app, .title = title },
            .width = 600,
            .height = 400,
        });
        if (response != .none) app.last = response;
        _ = app.runtime.end_frame();
    }

    fn take(app: *DockApp) Ui.Dock.Response {
        defer app.last = .none;
        return app.last;
    }
};

fn panel(number: u16) dock.PanelId {
    return .of(number);
}

/// Files and Editor on the left, Terminal on the right.
fn start_state() !dock.DockState {
    var state: dock.DockState = .init();
    try state.add_panel(state.root, panel(1));
    try state.add_panel(state.root, panel(2));
    try state.add_panel(state.root, panel(3));
    _ = try state.split_with(panel(3), state.root, .right);
    return state;
}

/// Presses at `from`, drags to `to` over two frames, and releases there.
fn drag_to(h: *harness.TestHarness(DockApp), app: *DockApp, from: Point, to: Point) !void {
    _ = try h.frame_with(app, &.{
        .{ .pointer_move = .{ .position = from } },
        .{ .pointer_press = .{ .position = from } },
    });
    _ = try h.frame_with(app, &.{.{ .pointer_move = .{ .position = to, .button = .left } }});
    _ = try h.frame_with(app, &.{.{ .pointer_move = .{ .position = to, .button = .left } }});
    _ = try h.frame_with(app, &.{.{ .pointer_release = .{ .position = to } }});
    _ = try h.settle(app);
}

fn save(state: *const dock.DockState, buffer: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try dock.serialize_layout(state, &writer);
    return writer.buffered();
}

test "titan: dock drags tabs between areas, splits, zooms and restores a saved layout" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const gpa = failing.allocator();
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var app: DockApp = .{ .runtime = &runtime, .theme = &theme, .state = try start_state() };
    var h: harness.TestHarness(DockApp) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    const left = app.state.find_panel(panel(1)).?.area;
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .tab }));
    try std.testing.expectEqual(2, h.snapshot.count(.by_role(.button, "Zoom")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.group, "Terminal")));

    // Tab drag between areas: Terminal onto the left tab bar, after Files. The right area is
    // left empty and goes.
    const terminal = (try h.find(.by_role(.tab, "Terminal"), null)).center();
    const files = try h.find(.by_role(.tab, "Files"), null);
    const after_files: Point = .{
        .x = files.rect.x + files.rect.width - 1,
        .y = files.center().y,
    };
    try drag_to(&h, &app, terminal, after_files);
    const moved: Ui.Dock.Moved = .{ .panel = panel(3), .area = left, .index = 1 };
    try std.testing.expectEqual(Ui.Dock.Response{ .moved = moved }, app.take());
    try std.testing.expectEqual(1, app.state.node_count());
    try std.testing.expectEqualSlices(
        dock.PanelId,
        &.{ panel(1), panel(3), panel(2) },
        app.state.tabs_of(left).?.items(),
    );
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.button, "Zoom")));

    // A split: Editor onto the right edge of the body of the area.
    const area = try h.find(.by_role(.group, "Terminal"), null);
    const editor = (try h.find(.by_role(.tab, "Editor"), null)).center();
    const right_edge: Point = .{
        .x = area.rect.x + area.rect.width - 4,
        .y = area.rect.y + area.rect.height * 0.6,
    };
    try drag_to(&h, &app, editor, right_edge);
    const split = app.take().split;
    try std.testing.expectEqual(panel(2), split.panel);
    try std.testing.expectEqual(dock.Edge.right, split.edge);
    try std.testing.expectEqual(3, app.state.node_count());
    try std.testing.expectEqual(split.area, app.state.find_panel(panel(2)).?.area);
    try std.testing.expectEqual(dock.Axis.horizontal, app.state.node(app.state.root).split.axis);
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.group, "Editor")));

    // Zoom fills the dock with one area; restore gives back the exact tree.
    var before_buffer: [512]u8 = undefined;
    const before = try save(&app.state, &before_buffer);
    const nodes_before = app.state.nodes;
    var zooms: [4]query.NodeIndex = undefined;
    try std.testing.expectEqual(2, h.snapshot.find_all(.by_role(.button, "Zoom"), &zooms));
    _ = try h.click_at(&app, h.snapshot.view(zooms[0]).center());
    try std.testing.expectEqual(Ui.Dock.Response{ .zoomed = left }, app.take());
    try std.testing.expectEqual(2, h.snapshot.count(.{ .role = .tab }));
    try std.testing.expectEqual(0, h.snapshot.count(.by_role(.group, "Editor")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.button, "Restore")));
    _ = try h.click(&app, .by_role(.button, "Restore"));
    try std.testing.expectEqual(Ui.Dock.Response{ .zoomed = null }, app.take());
    var after_buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(before, try save(&app.state, &after_buffer));
    try std.testing.expect(std.meta.eql(nodes_before, app.state.nodes));
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .tab }));

    // The divider between the two areas moves the split ratio.
    const left_area = try h.find(.by_role(.group, "Terminal"), null);
    const divider: Point = .{
        .x = left_area.rect.x + left_area.rect.width + 2,
        .y = left_area.center().y,
    };
    try drag_to(&h, &app, divider, .{ .x = divider.x + 60, .y = divider.y });
    const resized = app.take().resized;
    try std.testing.expectEqual(app.state.root, resized.area);
    try std.testing.expectApproxEqAbs(0.5 + 60.0 / 596.0, resized.ratio, 0.01);

    // Steady frames do not allocate.
    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    for (0..32) |_| _ = try h.frame(&app);
    try std.testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);

    // Saved layout: the loaded state draws the same dock.
    var saved_buffer: [512]u8 = undefined;
    const saved = try save(&app.state, &saved_buffer);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    app.state = try dock.deserialize_layout(arena.allocator(), saved);
    _ = try h.settle(&app);
    var loaded_buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(saved, try save(&app.state, &loaded_buffer));
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .tab }));
    try std.testing.expectEqual(2, h.snapshot.count(.by_role(.button, "Zoom")));
    try std.testing.expectError(
        error.Malformed,
        dock.deserialize_layout(arena.allocator(), saved[0 .. saved.len - 1]),
    );

    // Keyboard: a press activates a tab, Delete closes it.
    _ = try h.click(&app, .by_role(.tab, "Files"));
    // The loaded tree numbers its nodes in pre-order.
    const files_area = app.state.find_panel(panel(1)).?.area;
    const activated: Ui.Dock.Activated = .{ .area = files_area, .panel = panel(1) };
    try std.testing.expectEqual(Ui.Dock.Response{ .activated = activated }, app.take());
    _ = try h.key(&app, .delete, .none);
    try std.testing.expectEqual(Ui.Dock.Response{ .closed = panel(1) }, app.take());
    try std.testing.expectEqual(2, h.snapshot.count(.{ .role = .tab }));
    try std.testing.expectEqual(0, h.ctx.duplicate_ids);
}

test "titan: dock Left and Right move the active tab and the keyboard focus" {
    var runtime: core.Runtime = try .init(std.testing.allocator, .{});
    defer runtime.deinit(std.testing.allocator);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var state: dock.DockState = .init();
    try state.add_panel(state.root, panel(1));
    try state.add_panel(state.root, panel(2));
    try state.add_panel(state.root, panel(3));
    var app: DockApp = .{ .runtime = &runtime, .theme = &theme, .state = state };
    var h: harness.TestHarness(DockApp) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    const area = app.state.root;
    _ = try h.click(&app, .by_role(.tab, "Files"));
    _ = app.take();
    _ = try h.key(&app, .right, .none);
    const editor: Ui.Dock.Activated = .{ .area = area, .panel = panel(2) };
    try std.testing.expectEqual(Ui.Dock.Response{ .activated = editor }, app.take());
    _ = try h.key(&app, .right, .none);
    const terminal: Ui.Dock.Activated = .{ .area = area, .panel = panel(3) };
    try std.testing.expectEqual(Ui.Dock.Response{ .activated = terminal }, app.take());
    _ = try h.key(&app, .left, .none);
    try std.testing.expectEqual(Ui.Dock.Response{ .activated = editor }, app.take());
    // Delete closes the tab that has the focus: the active one.
    _ = try h.key(&app, .delete, .none);
    try std.testing.expectEqual(Ui.Dock.Response{ .closed = panel(2) }, app.take());
    try std.testing.expectEqualSlices(
        dock.PanelId,
        &.{ panel(1), panel(3) },
        app.state.tabs_of(area).?.items(),
    );
    try std.testing.expectEqual(0, h.ctx.duplicate_ids);
}

test "titan: dock ends a divider drag when a zoom hides the divider" {
    var runtime: core.Runtime = try .init(std.testing.allocator, .{});
    defer runtime.deinit(std.testing.allocator);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var app: DockApp = .{ .runtime = &runtime, .theme = &theme, .state = try start_state() };
    var h: harness.TestHarness(DockApp) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    const left = app.state.find_panel(panel(1)).?.area;
    // The 4 px divider sits in the middle of the 600 px dock.
    const divider: Point = .{ .x = 300, .y = 200 };
    const to: Point = .{ .x = divider.x + 60, .y = divider.y };
    _ = try h.frame_with(&app, &.{
        .{ .pointer_move = .{ .position = divider } },
        .{ .pointer_press = .{ .position = divider } },
    });
    _ = try h.frame_with(&app, &.{.{ .pointer_move = .{ .position = to, .button = .left } }});
    _ = try h.frame_with(&app, &.{.{ .pointer_move = .{ .position = to, .button = .left } }});
    try std.testing.expect(app.take() == .resized);
    const ratio = app.state.node(app.state.root).split.ratio;
    // The zoom comes from outside the dock while the divider is held.
    try std.testing.expectEqual(left, (try app.state.toggle_zoom(left)).?);
    _ = try h.frame(&app);
    _ = try h.frame_with(&app, &.{.{ .pointer_release = .{ .position = to } }});
    _ = try h.settle(&app);
    try std.testing.expectEqual(null, try app.state.toggle_zoom(left));
    _ = try h.settle(&app);
    try std.testing.expectEqual(Ui.Dock.Response.none, app.take());
    try std.testing.expectEqual(ratio, app.state.node(app.state.root).split.ratio);
}
