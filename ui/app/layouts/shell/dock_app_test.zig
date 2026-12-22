const std = @import("std");
const ui = @import("titan");
const App = @import("../../app.zig").App;
const dock = @import("dock.zig");
const frame_layout = @import("frame_layout.zig");
const palette_file = @import("../overlays/palette.zig");
const Testing = ui.testing.Testing;
const gpa = std.testing.allocator;

fn box(ctx: *ui.Context, tag: []const u8) !ui.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagMissing;
    return ctx.box_of(id) orelse error.BoxMissing;
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock frame: the views split below the chat draw under it in the center" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const sidebar = try box(ctx, "sidebar_card");
    const wide = try box(ctx, "center_card");
    try app.dock.split(.views, app.dock.find(.chat).leaf, .bottom);
    _ = try t.settle(ctx, &app);
    const chat = try box(ctx, "center_card");
    const views = try box(ctx, "right_card");
    try std.testing.expectEqual(sidebar.width, (try box(ctx, "sidebar_card")).width);
    // The center takes the width the right card left; the two share it, one over the other.
    try std.testing.expect(chat.width > wide.width);
    try std.testing.expectEqual(chat.x, views.x);
    try std.testing.expectEqual(chat.width, views.width);
    try std.testing.expect(views.y > chat.y + chat.height);
    const bottom = views.y + views.height;
    try std.testing.expectApproxEqAbs(wide.y + wide.height, bottom, 1);
}

fn drag(t: *Testing, ctx: *ui.Context, app: *App, from: ui.event.Point, to: ui.event.Point) !void {
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try t.push(.{ .motion = .{ .button = .left, .position = to } });
    _ = try ui.renderer.run_frame(ctx, t, app);
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    _ = try t.settle(ctx, app);
}

/// The center of `item`'s leaf's drop hint `drop`.
fn hint(ctx: *ui.Context, app: *App, item: dock.Item, drop: frame_layout.Drop) ui.event.Point {
    const rect = app.dock_placed.rects[@backingInt(app.dock.find(item).leaf)];
    return frame_layout.drop_hints(&ctx.metrics, rect).get(drop).center();
}

fn sidebar_edge(ctx: *ui.Context) !ui.event.Point {
    const card = try box(ctx, "sidebar_card");
    return .{ .x = card.x + card.width / 2, .y = card.y + 4 };
}

const Fixture = struct {
    app: App,
    ctx: *ui.Context,
    t: Testing,

    fn init(fixture: *Fixture) !void {
        fixture.app = .init(gpa);
        try fixture.app.set_current("s_dock");
        fixture.ctx = try ui.Context.create(gpa, .{});
        fixture.t = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
        _ = try fixture.t.settle(fixture.ctx, &fixture.app);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.t.deinit();
        fixture.ctx.destroy(gpa);
        fixture.app.deinit();
    }
};

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock drag: a stack's tabs reorder on its strip" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.dock.move(.views, f.app.dock.find(.chat).leaf, 1);
    _ = try f.t.settle(f.ctx, &f.app);
    const chat = try box(f.ctx, "dock_tab_chat");
    const from = (try box(f.ctx, "dock_tab_views")).center();
    try drag(&f.t, f.ctx, &f.app, from, .{ .x = chat.x + 2, .y = chat.center().y });
    const leaf = f.app.dock.leaf(f.app.dock.find(.chat).leaf).?;
    try std.testing.expectEqualSlices(dock.Item, &.{ .views, .chat }, leaf.slice());
    try std.testing.expectEqual(.views, leaf.shown());
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock drag: the panel tab joins the chat's stack through the center hint" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const from = (try box(f.ctx, "panel_tab")).center();
    const to = hint(f.ctx, &f.app, .chat, .center);
    try f.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try f.t.push(.{ .motion = .{ .button = .left, .position = to } });
    _ = try ui.renderer.run_frame(f.ctx, &f.t, &f.app);
    // The hints show over the hovered leaf, and the area the tab would take.
    for ([_][]const u8{
        "dock_hint_center", "dock_hint_left",   "dock_hint_right",
        "dock_hint_top",    "dock_hint_bottom", "dock_target",
    }) |tag| try std.testing.expect(f.ctx.find_tag(tag) != null);
    const leaf_rect = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
    try std.testing.expectEqual(leaf_rect.width, (try box(f.ctx, "dock_target")).width);
    try f.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(f.app.dock.find(.chat).leaf, f.app.dock.find(.views).leaf);
    try std.testing.expect(f.ctx.find_tag("dock_tab_views") != null);
    try std.testing.expect(f.ctx.find_tag("dock_hint_center") == null);
}

fn parent_split(app: *App, item: dock.Item) !dock.Split {
    const leaf = app.dock.find(item).leaf;
    return app.dock.split_of(app.dock.parents[@backingInt(leaf)]) orelse error.NoSplit;
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock drag: the sidebar's top edge splits it to the right of the chat" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const to = hint(f.ctx, &f.app, .chat, .right);
    try drag(&f.t, f.ctx, &f.app, try sidebar_edge(f.ctx), to);
    const joint = try parent_split(&f.app, .sidebar);
    try std.testing.expectEqual(.horizontal, joint.axis);
    try std.testing.expectEqual(f.app.dock.find(.chat).leaf, joint.first);
    try std.testing.expectEqual(f.app.dock.find(.sidebar).leaf, joint.second);
    const chat = try box(f.ctx, "center_card");
    try std.testing.expect((try box(f.ctx, "sidebar_card")).x > chat.x + chat.width);
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock drag: the panel tab splits the views below the chat" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const from = (try box(f.ctx, "panel_tab")).center();
    try drag(&f.t, f.ctx, &f.app, from, hint(f.ctx, &f.app, .chat, .bottom));
    const joint = try parent_split(&f.app, .views);
    try std.testing.expectEqual(.vertical, joint.axis);
    try std.testing.expectEqual(f.app.dock.find(.views).leaf, joint.second);
    const chat = try box(f.ctx, "center_card");
    try std.testing.expect((try box(f.ctx, "right_card")).y > chat.y + chat.height);
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock drag: the sidebar moves into a split below the views" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const to = hint(f.ctx, &f.app, .views, .bottom);
    try drag(&f.t, f.ctx, &f.app, try sidebar_edge(f.ctx), to);
    const joint = try parent_split(&f.app, .sidebar);
    try std.testing.expectEqual(.vertical, joint.axis);
    try std.testing.expectEqual(f.app.dock.find(.views).leaf, joint.first);
    try std.testing.expectEqual(f.app.dock.find(.sidebar).leaf, joint.second);
    const views = try box(f.ctx, "right_card");
    try std.testing.expect((try box(f.ctx, "sidebar_card")).y > views.y + views.height);
}
// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock layouts: Save layout, Load layout, Delete layout and Reset layout" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const app = &f.app;
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    app.palette.open_command();
    try std.testing.expect(has_row(app, &buffer, "Save layout"));
    try std.testing.expect(has_row(app, &buffer, "Reset layout"));
    try std.testing.expect(!has_row(app, &buffer, "Load layout: Layout 1"));

    try app.dock.split(.views, app.dock.find(.chat).leaf, .bottom);
    const split = app.dock;
    app.dock_command(.save_layout);
    try std.testing.expect(app.ui_state.docks.saved[0] != null);
    try std.testing.expect(has_row(app, &buffer, "Load layout: Layout 1"));
    try std.testing.expect(has_row(app, &buffer, "Delete layout: Layout 1"));
    try std.testing.expect(!has_row(app, &buffer, "Load layout: Layout 2"));

    app.dock_command(.reset_layout);
    try std.testing.expectEqual(dock.Tree.default.sides(), app.dock.sides());
    try std.testing.expect(app.ui_state.docks.last != null);
    _ = try f.t.settle(f.ctx, app);
    try std.testing.expect(f.ctx.find_tag("right_card") != null);

    app.dock_command(.{ .load_layout = 0 });
    try std.testing.expectEqual(split.root, app.dock.root);
    const joint = app.dock.split_of(app.dock.parents[@backingInt(app.dock.find(.views).leaf)]);
    try std.testing.expectEqual(.vertical, (joint orelse return error.NoSplit).axis);
    const last = app.ui_state.docks.last orelse return error.NoTree;
    try std.testing.expectEqual(app.dock.root, last.root);

    app.dock_command(.{ .delete_layout = 0 });
    try std.testing.expectEqual(null, app.ui_state.docks.saved[0]);
    try std.testing.expect(!has_row(app, &buffer, "Load layout: Layout 1"));
    // A load of an empty slot keeps the tree.
    app.dock_command(.{ .load_layout = 0 });
    try std.testing.expectEqual(.vertical, (try parent_split(app, .views)).axis);
}

fn has_row(app: *App, buffer: *[palette_file.ROWS_MAX]palette_file.Row, label: []const u8) bool {
    for (app.palette.rows(&app.status, buffer)) |row| {
        if (std.mem.eql(u8, row.label, label)) return true;
    }
    return false;
}
// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock layouts: the last tree comes back at start; a broken one gives the default" {
    var tree: dock.Tree = .default;
    try tree.split(.sidebar, tree.find(.views).leaf, .bottom);
    var broken: dock.Tree = .default;
    broken.nodes[4] = .free;
    for ([_]dock.Tree{ tree, broken }, [_]dock.Axis{ .vertical, .horizontal }) |last, axis| {
        var app: App = .init(gpa);
        defer app.deinit();
        app.ui_state.docks.last = last;
        const ctx = try ui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        try std.testing.expect(app.dock.valid());
        try std.testing.expectEqual(axis, (try parent_split(&app, .sidebar)).axis);
    }
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock layouts: a drop keeps the new tree as the last tree" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const from = (try box(f.ctx, "panel_tab")).center();
    try drag(&f.t, f.ctx, &f.app, from, hint(f.ctx, &f.app, .chat, .bottom));
    const last = f.app.ui_state.docks.last orelse return error.NoTree;
    try std.testing.expectEqual(f.app.dock.root, last.root);
    const views_leaf = last.find(.views).leaf;
    try std.testing.expect(last.split_of(last.parents[@backingInt(views_leaf)]) != null);
}
fn floating(app: *App, item: dock.Item) !dock.Float {
    const slot = app.dock.float_of(app.dock.find(item).leaf) orelse return error.NotFloating;
    return app.dock.floats[slot];
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// the reference repo shows one window only (no floating windows).
test "dock float: a drop outside the main window opens a window for the panel there" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.window_origin = .{ .x = 100, .y = 50 };
    try drag(&f.t, f.ctx, &f.app, try sidebar_edge(f.ctx), .{ .x = -80, .y = 300 });
    const float = try floating(&f.app, .sidebar);
    // The window's corner is under the pointer on the desktop, less the grab offset.
    try std.testing.expectEqual(100 - 80 - 24, float.rect.x);
    try std.testing.expectEqual(50 + 300 - 12, float.rect.y);
    try std.testing.expect(float.rect.width >= 320);
    try std.testing.expect(float.rect.height >= 240);
    try std.testing.expect(f.ctx.find_tag("sidebar_card") == null);
    const last = f.app.ui_state.docks.last orelse return error.NoTree;
    try std.testing.expect(last.float_of(last.find(.sidebar).leaf) != null);
    // The chat floats too when dropped outside the main window.
    try f.app.dock.move(.views, f.app.dock.find(.chat).leaf, 1);
    _ = try f.t.settle(f.ctx, &f.app);
    const tab = (try box(f.ctx, "dock_tab_chat")).center();
    try drag(&f.t, f.ctx, &f.app, tab, .{ .x = -80, .y = 300 });
    try std.testing.expect(f.app.dock.float_of(f.app.dock.find(.chat).leaf) != null);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// the reference repo shows one window only (no floating windows).
test "dock float: chat floats in its own window, draws, and docks back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const from = (try box(f.ctx, "main_tab")).center();
    const to = hint(f.ctx, &f.app, .views, .window);
    try drag(&f.t, f.ctx, &f.app, from, to);
    const slot = f.app.dock.float_of(f.app.dock.find(.chat).leaf) orelse return error.NotFloating;
    try std.testing.expect(f.ctx.find_tag("center_card") == null);
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 640, .height = 500 }, 1));
    defer t.deinit();
    var screen = f.app.float_screen(slot);
    _ = try t.settle(ctx, &screen);
    try std.testing.expect(ctx.find_tag("center_card") != null);
    f.app.dock_float_close(slot);
    try std.testing.expectEqual(dock.Index.none, f.app.dock.floats[slot].root);
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("center_card") != null);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// the reference repo shows one window only (no floating windows).
test "dock float: the New window hint opens a window for the panel" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const from = (try box(f.ctx, "panel_tab")).center();
    const to = hint(f.ctx, &f.app, .chat, .window);
    try f.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try f.t.push(.{ .motion = .{ .button = .left, .position = to } });
    _ = try ui.renderer.run_frame(f.ctx, &f.t, &f.app);
    try std.testing.expect(f.ctx.find_tag("dock_hint_window") != null);
    try f.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    _ = try f.t.settle(f.ctx, &f.app);
    const float = try floating(&f.app, .views);
    try std.testing.expectEqual(@as(i32, @intFromFloat(to.x)) - 24, float.rect.x);
    try std.testing.expect(f.ctx.find_tag("right_card") == null);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// the reference repo shows one window only (no floating windows).
test "dock float: the window draws its panel; a drag from it splits the main window" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const rect: dock.WindowRect = .{ .x = 1500, .y = 100, .width = 400, .height = 600 };
    const slot = try f.app.dock.float(.views, rect);
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("right_card") == null);
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 600 }, 1));
    defer t.deinit();
    var screen = f.app.float_screen(slot);
    _ = try t.settle(ctx, &screen);
    try std.testing.expect(ctx.find_tag("right_card") != null);
    try std.testing.expect(ctx.find_tag("sidebar_card") == null);
    // The pointer leaves the floating window over the main window's right hint of the chat.
    const target = hint(f.ctx, &f.app, .chat, .right);
    const to: ui.event.Point = .{ .x = target.x - 1500, .y = target.y - 100 };
    const from = (try box(ctx, "panel_tab")).center();
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try t.push(.{ .motion = .{ .button = .left, .position = to } });
    _ = try ui.renderer.run_frame(ctx, &t, &screen);
    try std.testing.expect(f.app.take_dock_redraw());
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("dock_hint_right") != null);
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    _ = try t.settle(ctx, &screen);
    _ = try f.t.settle(f.ctx, &f.app);
    const joint = try parent_split(&f.app, .views);
    try std.testing.expectEqual(.horizontal, joint.axis);
    try std.testing.expectEqual(f.app.dock.find(.views).leaf, joint.second);
    try std.testing.expectEqual(dock.Index.none, f.app.dock.floats[slot].root);
    try std.testing.expect(f.ctx.find_tag("right_card") != null);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// the reference repo shows one window only (no floating windows).
test "dock float: closing the window docks the panel back where it was" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const rect: dock.WindowRect = .{ .x = 10, .y = 10, .width = 400, .height = 600 };
    const slot = try f.app.dock.float(.views, rect);
    _ = try f.t.settle(f.ctx, &f.app);
    f.app.dock_float_close(slot);
    try std.testing.expectEqual(dock.Index.none, f.app.dock.floats[slot].root);
    const last = f.app.ui_state.docks.last orelse return error.NoTree;
    try std.testing.expectEqual(dock.Index.none, last.floats[slot].root);
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("right_card") != null);
    const joint = try parent_split(&f.app, .views);
    try std.testing.expectEqual(f.app.dock.find(.views).leaf, joint.second);
    try std.testing.expectEqual(0.6, joint.ratio);
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in the reference repo shows no dock tree (tabs reorder in one strip only).
test "dock drag: dragging the Git tab to the bottom edge splits and Reset layout restores" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.diff.surface = .git;
    _ = try f.t.settle(f.ctx, &f.app);
    const from = (try box(f.ctx, "panel_tab")).center();
    const chat = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
    const bottom_edge: ui.event.Point = .{
        .x = chat.center().x,
        .y = chat.y + chat.height - 24,
    };
    try f.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try f.t.push(.{ .motion = .{ .button = .left, .position = bottom_edge } });
    _ = try ui.renderer.run_frame(f.ctx, &f.t, &f.app);
    try std.testing.expect(f.ctx.find_tag("dock_hint_bottom") != null);
    try std.testing.expect(f.ctx.find_tag("dock_target") != null);
    try f.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = bottom_edge } });
    _ = try f.t.settle(f.ctx, &f.app);
    const joint = try parent_split(&f.app, .views);
    try std.testing.expectEqual(.vertical, joint.axis);
    f.app.dock_command(.reset_layout);
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(.horizontal, (try parent_split(&f.app, .views)).axis);
}

// no reference test: git grep -n -i "dock_split" a0301b53d -- src/gui in
// the reference repo shows no dock split tree (fixed right panel only).
test "dock split: dragging a vertical dock divider changes the split ratio and saves it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.dock.split(.views, f.app.dock.find(.chat).leaf, .bottom);
    _ = try f.t.settle(f.ctx, &f.app);
    const chat_rect = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
    const start: ui.event.Point = .{
        .x = chat_rect.x + chat_rect.width / 2,
        .y = chat_rect.y + chat_rect.height + 1,
    };
    const end: ui.event.Point = .{ .x = start.x, .y = start.y + 100 };
    try drag(&f.t, f.ctx, &f.app, start, end);
    const joint = try parent_split(&f.app, .views);
    try std.testing.expectEqual(.vertical, joint.axis);
    try std.testing.expect(joint.ratio > 0.55);
    const last = f.app.ui_state.docks.last orelse return error.NoTree;
    const saved = last.split_of(last.parents[@backingInt(last.find(.views).leaf)]).?;
    try std.testing.expectEqual(joint.ratio, saved.ratio);
}

// no reference test: git grep -n -i "dock_split" a0301b53d -- src/gui in
// the reference repo shows no dock split tree (fixed right panel only); the user
// asked for the window layout to stay over a restart (lane WX, 2026-12-03).
test "dock layouts: a split and its divider come back after a restart through the state file" {
    const state_file = @import("../../state/state.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ratio: f32 = 0;
    {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.app.dock.split(.views, f.app.dock.find(.chat).leaf, .bottom);
        _ = try f.t.settle(f.ctx, &f.app);
        const chat_rect = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
        const start: ui.event.Point = .{
            .x = chat_rect.x + chat_rect.width / 2,
            .y = chat_rect.y + chat_rect.height + 1,
        };
        try drag(&f.t, f.ctx, &f.app, start, .{ .x = start.x, .y = start.y + 100 });
        ratio = (try parent_split(&f.app, .views)).ratio;
        try std.testing.expect(ratio > 0.55);
        try state_file.save(gpa, io, tmp.dir, ".", &f.app.ui_state);
    }
    // A new app reads the state file at start, as after a quit.
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    app.ui_state.deinit(gpa);
    app.ui_state = try state_file.load(gpa, io, tmp.dir, ".", .{});
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const joint = try parent_split(&app, .views);
    try std.testing.expectEqual(.vertical, joint.axis);
    try std.testing.expectEqual(ratio, joint.ratio);
}

// no reference test: git grep -n -i "dock_split" a0301b53d -- src/gui in
// the reference repo shows no dock split tree (fixed right panel only).
test "dock split: dragging a horizontal dock divider in a floating window changes its ratio" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const rect: dock.WindowRect = .{ .x = 100, .y = 100, .width = 600, .height = 500 };
    const slot = try f.app.dock.float(.views, rect);
    try f.app.dock.split(.sidebar, f.app.dock.floats[slot].root, .right);
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 600, .height = 500 }, 1));
    defer t.deinit();
    var screen = f.app.float_screen(slot);
    _ = try t.settle(ctx, &screen);
    const views_rect = f.app.dock_float_placed[slot].rects[@backingInt(f.app.dock.find(.views).leaf)];
    const start: ui.event.Point = .{
        .x = views_rect.x + views_rect.width + 1,
        .y = views_rect.y + views_rect.height / 2,
    };
    const end: ui.event.Point = .{ .x = start.x - 100, .y = start.y };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try t.push(.{ .motion = .{ .button = .left, .position = end } });
    _ = try ui.renderer.run_frame(ctx, &t, &screen);
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
    _ = try t.settle(ctx, &screen);
    const joint = try parent_split(&f.app, .sidebar);
    try std.testing.expectEqual(.horizontal, joint.axis);
    try std.testing.expect(joint.ratio < 0.4);
}

// no reference test: git grep -n -i "dock_drop" a0301b53d -- src/gui in
// the reference repo shows no dock drop zones (fixed right panel only).
test "dock split: dropping on a pane outer edge splits it and dropping on its strip joins it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const chat_rect = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
    const from = (try box(f.ctx, "panel_tab")).center();
    const bottom_edge: ui.event.Point = .{
        .x = chat_rect.x + chat_rect.width / 2,
        .y = chat_rect.y + chat_rect.height - 12,
    };
    try drag(&f.t, f.ctx, &f.app, from, bottom_edge);
    const joint = try parent_split(&f.app, .views);
    try std.testing.expectEqual(.vertical, joint.axis);
    try std.testing.expectEqual(f.app.dock.find(.views).leaf, joint.second);
    const chat_after = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
    const from2 = (try box(f.ctx, "panel_tab")).center();
    const strip_point: ui.event.Point = .{
        .x = chat_after.x + chat_after.width - 24,
        .y = chat_after.y + 12,
    };
    try drag(&f.t, f.ctx, &f.app, from2, strip_point);
    try std.testing.expectEqual(f.app.dock.find(.chat).leaf, f.app.dock.find(.views).leaf);
}

// no reference test: git grep -n -i "dock_open" a0301b53d -- src/gui in
// the reference repo shows no dockable tab kinds (fixed right panel only).
test "dock panels: every tab kind draws, drags to another strip, splits, floats and closes" {
    const kinds = [_]dock.Item{ .files, .file, .plan, .subagent, .settings };
    inline for (kinds) |kind| {
        const tag = "dock_tab_" ++ @tagName(kind);
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        f.app.dock_open(kind, f.app.dock.find(.views).leaf);
        _ = try f.t.settle(f.ctx, &f.app);
        try std.testing.expect(f.ctx.find_tag(tag) != null);
        // Drag to chat tab strip.
        const chat_rect = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
        try drag(
            &f.t,
            f.ctx,
            &f.app,
            (try box(f.ctx, tag)).center(),
            .{ .x = chat_rect.x + chat_rect.width - 24, .y = chat_rect.y + 12 },
        );
        try std.testing.expectEqual(f.app.dock.find(.chat).leaf, f.app.dock.find(kind).leaf);
        // Drag to bottom edge to split.
        const chat_after = f.app.dock_placed.rects[@backingInt(f.app.dock.find(.chat).leaf)];
        try drag(
            &f.t,
            f.ctx,
            &f.app,
            (try box(f.ctx, tag)).center(),
            .{ .x = chat_after.x + chat_after.width / 2, .y = chat_after.y + chat_after.height - 12 },
        );
        const joint = try parent_split(&f.app, kind);
        try std.testing.expectEqual(.vertical, joint.axis);
        // Drag outside main window to float.
        try drag(&f.t, f.ctx, &f.app, (try box(f.ctx, tag)).center(), .{ .x = -80, .y = 300 });
        const slot = f.app.dock.float_of(f.app.dock.find(kind).leaf) orelse return error.NotFloating;
        const ctx = try ui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 500, .height = 400 }, 1));
        defer t.deinit();
        var screen = f.app.float_screen(slot);
        _ = try t.settle(ctx, &screen);
        try std.testing.expect(ctx.find_tag(tag) != null);
        // Close floating window -> docks back.
        f.app.dock_float_close(slot);
        try std.testing.expectEqual(dock.Index.none, f.app.dock.floats[slot].root);
        _ = try f.t.settle(f.ctx, &f.app);
        try std.testing.expect(f.ctx.find_tag(tag) != null);
        // Close panel -> removed from dock tree.
        f.app.dock_close(kind);
        try std.testing.expect(!f.app.dock.contains(kind));
        try std.testing.expect(f.app.dock.valid());
    }
}

// no reference test: git grep -n -i "layout_save" a0301b53d -- src/gui in
// the reference repo shows no saved dock layouts.
test "dock layouts: dock_save_named saves under a custom name and lists it in the palette" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    try app.dock.split(.views, app.dock.find(.chat).leaf, .bottom);
    app.dock_save_named("Review");
    try std.testing.expectEqualStrings("Review", app.ui_state.docks.name_of(0));
    try std.testing.expect(app.palette.layouts_saved.isSet(0));
    try std.testing.expectEqualStrings("Load layout: Review", app.palette.load_layout_label(0));
    try std.testing.expectEqualStrings("Delete layout: Review", app.palette.delete_layout_label(0));
    app.dock_command(.reset_layout);
    app.dock_command(.{ .load_layout = 0 });
    const joint = try parent_split(&app, .views);
    try std.testing.expectEqual(.vertical, joint.axis);
    app.dock_command(.{ .delete_layout = 0 });
    try std.testing.expectEqual(null, app.ui_state.docks.saved[0]);
    try std.testing.expectEqualStrings("Layout 1", app.ui_state.docks.name_of(0));
}

// no reference test: git grep -n -i "dock_open" a0301b53d -- src/gui in
// the reference repo shows no dock panels (zig-gui-tabs-dock-freely-like-imgui).
test "dock launcher: + menu items open their own dock panel and second click focuses" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.terminals.available = true;
    _ = try f.t.settle(f.ctx, &f.app);

    const Case = struct { tag: []const u8, item: dock.Item };
    const cases = [_]Case{
        .{ .tag = "view_files", .item = .files },
        .{ .tag = "view_plan", .item = .plan },
    };
    const chat_leaf = f.app.dock.find(.chat).leaf;
    for (cases) |c| {
        f.app.dock.show(.chat);
        _ = try f.t.settle(f.ctx, &f.app);
        try f.t.click_tag(f.ctx, "center_plus");
        _ = try f.t.settle(f.ctx, &f.app);
        try f.t.click_tag(f.ctx, c.tag);
        _ = try f.t.settle(f.ctx, &f.app);
        try std.testing.expect(f.app.dock.contains(c.item));
        const place = f.app.dock.find(c.item);
        try std.testing.expectEqual(chat_leaf, place.leaf);
        try std.testing.expectEqual(c.item, f.app.dock.leaf(chat_leaf).?.shown());
        const len_after_first = f.app.dock.leaf(chat_leaf).?.len;

        // Switch away, click again -> focuses existing panel without duplicate.
        f.app.dock.show(.chat);
        _ = try f.t.settle(f.ctx, &f.app);
        try f.t.click_tag(f.ctx, "center_plus");
        _ = try f.t.settle(f.ctx, &f.app);
        try f.t.click_tag(f.ctx, c.tag);
        _ = try f.t.settle(f.ctx, &f.app);
        try std.testing.expectEqual(c.item, f.app.dock.leaf(chat_leaf).?.shown());
        try std.testing.expectEqual(len_after_first, f.app.dock.leaf(chat_leaf).?.len);
    }

    // Diff focuses the views panel and shows diff surface.
    f.app.dock.show(.chat);
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "center_plus");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "view_diff");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(.views, f.app.dock.leaf(f.app.dock.find(.views).leaf).?.shown());
    try std.testing.expectEqual(.diff, f.app.diff.surface);
}

fn type_string(t: *Testing, text: []const u8) !void {
    for (text) |byte| try t.type_char(byte);
}

// no reference test: git grep -n -i "layout_save" a0301b53d -- src/gui in
// the reference repo shows no saved dock layouts or layout name modal.
test "dock layouts: palette Save layout opens modal, refuses empty/dup, saves Enter, cancels Esc" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.dock.split(.views, f.app.dock.find(.chat).leaf, .bottom);
    _ = try f.t.settle(f.ctx, &f.app);

    // Open command palette and pick "Save layout".
    f.app.palette.open_command();
    _ = try f.t.settle(f.ctx, &f.app);
    try type_string(&f.t, "Save layout");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("layout_save_dialog") != null);
    try std.testing.expect(f.ctx.find_tag("layout_name_input") != null);

    // Empty name refused with visible error message.
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("layout_save_dialog") != null);
    try std.testing.expect(f.ctx.find_tag("layout_name_error") != null);
    try std.testing.expectEqual(null, f.app.ui_state.docks.saved[0]);

    // Esc cancels without saving.
    try f.t.press_key(.escape, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("layout_save_dialog") == null);
    try std.testing.expectEqual(null, f.app.ui_state.docks.saved[0]);

    // Re-open, type "Work", Enter saves.
    f.app.palette.open_command();
    _ = try f.t.settle(f.ctx, &f.app);
    try type_string(&f.t, "Save layout");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try type_string(&f.t, "Work");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("layout_save_dialog") == null);
    try std.testing.expect(f.app.ui_state.docks.saved[0] != null);
    try std.testing.expectEqualStrings("Work", f.app.ui_state.docks.name_of(0));
    try std.testing.expectEqualStrings("Load layout: Work", f.app.palette.load_layout_label(0));
    try std.testing.expectEqualStrings("Delete layout: Work", f.app.palette.delete_layout_label(0));

    // Duplicate name refused with visible error message.
    f.app.palette.open_command();
    _ = try f.t.settle(f.ctx, &f.app);
    try type_string(&f.t, "Save layout");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try type_string(&f.t, "Work");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("layout_save_dialog") != null);
    try std.testing.expect(f.ctx.find_tag("layout_name_error") != null);
    try std.testing.expectEqual(null, f.app.ui_state.docks.saved[1]);
    try f.t.press_key(.escape, .{});
    _ = try f.t.settle(f.ctx, &f.app);

    // Reset, then Load "Work" via command palette, then Delete "Work" via command palette.
    f.app.dock_command(.reset_layout);
    f.app.palette.open_command();
    _ = try f.t.settle(f.ctx, &f.app);
    try type_string(&f.t, "Load layout: Work");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    const joint = try parent_split(&f.app, .views);
    try std.testing.expectEqual(.vertical, joint.axis);

    f.app.palette.open_command();
    _ = try f.t.settle(f.ctx, &f.app);
    try type_string(&f.t, "Delete layout: Work");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.press_key(.enter, .{});
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.ui_state.docks.saved[0]);
}

/// The box of the first drawn command of `kind` ("rectangle", "text") that holds `part`, inside
/// `within` when given.
fn drawn(
    recorded: []const u8,
    kind: []const u8,
    part: []const u8,
    within: ?ui.metrics.Rect,
) !ui.metrics.Rect {
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, fields.next() orelse continue, kind)) continue;
        if (std.mem.find(u8, line, part) == null) continue;
        const at = fields.next() orelse continue;
        const size = fields.next() orelse continue;
        const x, const y = std.mem.cutScalar(u8, at, ',') orelse continue;
        const w, const h = std.mem.cutScalar(u8, size, 'x') orelse continue;
        const rect: ui.metrics.Rect = .{
            .x = try std.fmt.parseFloat(f32, x),
            .y = try std.fmt.parseFloat(f32, y),
            .width = try std.fmt.parseFloat(f32, w),
            .height = try std.fmt.parseFloat(f32, h),
        };
        if (within) |area| {
            if (rect.x < area.x or rect.x + rect.width > area.x + area.width) continue;
            if (rect.y < area.y or rect.y + rect.height > area.y + area.height) continue;
        }
        return rect;
    }
    return error.NotDrawn;
}

/// The chat's stack holds Files and Settings; Plan is split to the chat's right.
fn split_stacks(app: *App) !void {
    const chat = app.dock.find(.chat).leaf;
    app.dock_open(.files, chat);
    app.dock_open(.settings, chat);
    app.dock.show(.chat);
    app.dock_open(.plan, app.dock.find(.views).leaf);
    try app.dock.split(.plan, chat, .right);
}

/// Checks the drawn tab `tag`: its icon at the tab padding, its label one tab gap after it, and
/// (closable) its × one tab gap after the label with half a padding after it.
fn expect_tab(
    recorded: []const u8,
    ctx: *ui.Context,
    tag: []const u8,
    icon: []const u8,
    close: ?[]const u8,
) !void {
    const sizes = @import("../../pages/diff/diff_view.zig").Sizes.of(&ctx.metrics);
    const tab = try box(ctx, tag);
    try std.testing.expectEqual(sizes.tab_height, tab.height);
    const glyph = try drawn(recorded, "text", icon, tab);
    try std.testing.expectEqual(tab.x + sizes.tab_pad, glyph.x);
    const label = try drawn(recorded, "text", "role=small", tab);
    try std.testing.expectEqual(glyph.x + glyph.width + sizes.tab_gap, label.x);
    const close_tag = close orelse return;
    const square = try box(ctx, close_tag);
    try std.testing.expectEqual(sizes.tab_close, square.width);
    try std.testing.expectEqual(label.x + label.width + sizes.tab_gap, square.x);
    try std.testing.expectEqual(tab.x + tab.width, square.x + square.width + sizes.tab_pad / 2);
    _ = try drawn(recorded, "text", "icon=close", square);
}

// no reference test: git grep -n -i 'dock' a0301b53d -- src/gui (odin/ymir) shows no dock
// strip; the tab geometry is tab_strip_tab (src/gui/app_tabs.odin:262-330).
test "dock strip: each panel draws as the Diff tab does: icon, label and × at the insets" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1637, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try split_stacks(&app);
    _ = try t.settle(ctx, &app);
    const recorded = t.recorded();
    const sizes = @import("../../pages/diff/diff_view.zig").Sizes.of(&ctx.metrics);
    // The strip is the session strip: the same height and fill, the tabs on its bottom edge.
    const strip = try drawn(recorded, "rectangle", "tag=dock_tabs", null);
    const session = try drawn(recorded, "rectangle", "tag=center_tabs", null);
    try std.testing.expectEqual(session.height, strip.height);
    const fill = "color=tab_bar radius=none tag=";
    _ = try drawn(recorded, "rectangle", fill ++ "dock_tabs", null);
    const active = try box(ctx, "dock_tab_chat");
    const main = try box(ctx, "main_tab");
    try std.testing.expectEqual(main.height, active.height);
    try std.testing.expectEqual(strip.y + strip.height, active.y + active.height);
    try expect_tab(recorded, ctx, "dock_tab_chat", "icon=message_square", null);
    try expect_tab(recorded, ctx, "dock_tab_files", "icon=folder", "dock_close_files");
    try expect_tab(recorded, ctx, "dock_tab_settings", "icon=settings", "dock_close_settings");
    // A label with room stays whole.
    _ = try drawn(recorded, "text", "\"Settings\"", try box(ctx, "dock_tab_settings"));
    // The one panel of a pane draws the same tab, with no "+" before it.
    try expect_tab(recorded, ctx, "dock_tab_plan", "icon=list_todo", "dock_close_plan");
    const plan = try box(ctx, "dock_tab_plan");
    const before: ui.metrics.Rect = .{ .x = plan.x - 40, .y = plan.y, .width = 40, .height = 30 };
    try std.testing.expectError(error.NotDrawn, drawn(recorded, "text", "icon=plus", before));
    // The × is the close icon of the tab, as on the Diff tab, never a loose "×" text.
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "\"×\"") == null) continue;
        try std.testing.expect(std.mem.find(u8, line, "icon=close") != null);
    }
    // Same insets as the Diff tab.
    const diff_tab = try box(ctx, "panel_tab");
    const diff_icon = try drawn(recorded, "text", "icon=file_diff", diff_tab);
    const files = try box(ctx, "dock_tab_files");
    const files_icon = try drawn(recorded, "text", "icon=folder", files);
    try std.testing.expectEqual(diff_icon.x - diff_tab.x, files_icon.x - files.x);
    try std.testing.expectEqual(diff_tab.height, files.height);
    try std.testing.expectEqual(sizes.tab_height, diff_tab.height);
}

// reference: src/gui/app_tabs.odin:285 (the active tab runs TAB_STRIP_H - TAB_TOP down to the
// strip bottom) and :288 (panel_color fill, rounded top corners, square bottom; an idle tab
// no fill).
test "dock strip: the active tab is a notebook tab down to the strip bottom, an idle one no box" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1637, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try split_stacks(&app);
    _ = try t.settle(ctx, &app);
    const recorded = t.recorded();
    const sizes = @import("../../pages/diff/diff_view.zig").Sizes.of(&ctx.metrics);
    try std.testing.expectEqual(30, sizes.tab_height);
    try std.testing.expectEqual(32, sizes.strip);
    // Main, a dock stack's tab, a single panel's tab and the views card's Diff tab.
    const tags = [_][]const u8{ "main_tab", "dock_tab_chat", "dock_tab_plan", "panel_tab" };
    const strips = [_][]const u8{ "center_tabs", "dock_tabs", "dock_tabs", "panel_tabs" };
    for (tags, strips) |tag, strip_tag| {
        const tab = try box(ctx, tag);
        const part = try std.mem.concat(gpa, u8, &.{ "color=tab_active radius=round tag=", tag });
        defer gpa.free(part);
        const fill = try drawn(recorded, "rectangle", part, null);
        try std.testing.expectEqual(tab, fill);
        try std.testing.expectEqual(sizes.tab_height, fill.height);
        // The bottom edge is the strip bottom: the content pane starts there.
        const strip = try drawn(recorded, "rectangle", strip_tag, .{
            .x = fill.x - 2000,
            .y = fill.y - 2,
            .width = 4000,
            .height = sizes.strip,
        });
        try std.testing.expectEqual(strip.y + strip.height, fill.y + fill.height);
    }
    for ([_][]const u8{ "dock_tab_files", "dock_tab_settings" }) |tag| {
        const tab = try box(ctx, tag);
        try std.testing.expectError(
            error.NotDrawn,
            drawn(recorded, "rectangle", "color=tab_active", tab),
        );
        const own = drawn(recorded, "rectangle", "tag=dock_tab_", tab);
        try std.testing.expectError(error.NotDrawn, own);
    }
}

/// The text `label` drawn anywhere under the bottom edge of the tab `tag`.
fn below_tab(
    recorded: []const u8,
    ctx: *ui.Context,
    tag: []const u8,
    label: []const u8,
) !ui.metrics.Rect {
    const tab = try box(ctx, tag);
    const area: ui.metrics.Rect = .{
        .x = 0,
        .y = tab.y + tab.height,
        .width = ctx.metrics.size.width,
        .height = ctx.metrics.size.height - tab.y - tab.height,
    };
    return drawn(recorded, "text", label, area);
}

// no reference test: git grep -n -e files_back -e '"Settings"' a0301b53d -- src/gui (odin/ymir)
// shows no dock panel; the user decision of 12-02 removes the second title under a dock tab.
test "dock strip: Files and Settings draw no second title under their tab" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1637, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    app.dock_open(.files, app.dock.find(.views).leaf);
    try std.testing.expect(app.files.open(.{ .path = "src/main.zig" }));
    app.dock_open(.file, app.dock.find(.files).leaf);
    _ = try t.settle(ctx, &app);
    _ = try drawn(t.recorded(), "text", "\"Files\"", try box(ctx, "dock_tab_files"));
    const files_title = below_tab(t.recorded(), ctx, "dock_tab_files", "\"Files\"");
    try std.testing.expectError(error.NotDrawn, files_title);
    _ = try drawn(t.recorded(), "text", "\"main.zig\"", try box(ctx, "dock_tab_file"));
    // Clicking Files switches back to the tree; closing the File tab closes the open file.
    try t.click((try box(ctx, "dock_tab_files")).center());
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqualStrings("src/main.zig", app.files.open_path().?);
    try t.click((try box(ctx, "dock_close_file")).center());
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqual(null, app.files.open_path());
    app.dock_open(.settings, app.dock.find(.views).leaf);
    _ = try t.settle(ctx, &app);
    _ = try drawn(t.recorded(), "text", "\"Settings\"", try box(ctx, "dock_tab_settings"));
    const settings_title = below_tab(t.recorded(), ctx, "dock_tab_settings", "\"Settings\"");
    try std.testing.expectError(error.NotDrawn, settings_title);
    _ = try below_tab(t.recorded(), ctx, "dock_tab_settings", "for full settings");
}

// no reference test: git grep -n -i 'dock' a0301b53d -- src/gui (odin/ymir) shows no dock
// strip; a cut tab label ends in "…" (src/gui/app_tabs.odin:313-330 keeps the ×).
test "dock strip: a narrow pane cuts the labels with … and keeps each × in its tab" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 900, .height = 700 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try split_stacks(&app);
    const chat = app.dock.find(.chat).leaf;
    app.dock_open(.settings, chat);
    app.dock.show(.chat);
    _ = try t.settle(ctx, &app);
    const recorded = t.recorded();
    const pane = app.dock_placed.rects[@backingInt(chat)];
    const tab = try box(ctx, "dock_tab_settings");
    _ = try drawn(recorded, "text", "…", tab);
    const square = try box(ctx, "dock_close_settings");
    try std.testing.expect(square.x + square.width <= tab.x + tab.width);
    try std.testing.expect(square.x + square.width <= pane.x + pane.width);
    try std.testing.expect(tab.x + tab.width <= pane.x + pane.width);
}

// reference: src/gui/app_panel.odin:84-86 (the Changes tab is closable; its × hides the panel,
// as Cmd+D does); testdata/headless/terminal_close.txt:17 clicks the second × of the strip.
test "dock strip: the views tab has a × that hides the panel" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    app.dock_open(.files, app.dock.find(.views).leaf);
    _ = try t.settle(ctx, &app);
    try std.testing.expect(app.panels.shown(.right));
    const square = try box(ctx, "dock_close_views");
    try t.click(square.center());
    _ = try t.settle(ctx, &app);
    try std.testing.expect(!app.panels.shown(.right));
    // The panel stays in the tree: Cmd+D shows it again.
    try std.testing.expect(app.dock.find_opt(.views) != null);
}

test "right pane strip: each terminal tab names its terminal and its × closes it" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try app.terminals.open();
    try app.terminals.open();
    _ = try t.settle(ctx, &app);
    const strip = try box(ctx, "panel_tabs");
    _ = try drawn(t.recorded(), "text", "\"Diff\"", strip);
    _ = try drawn(t.recorded(), "text", "\"Terminal 1\"", strip);
    const t2 = try drawn(t.recorded(), "text", "\"Terminal 2\"", strip);
    // Click the close button of Terminal 2 (the rightmost close icon inside its tab).
    const t2_close = try drawn(t.recorded(), "text", "icon=close", .{
        .x = t2.x + t2.width,
        .y = strip.y,
        .width = 40,
        .height = strip.height,
    });
    try t.click(t2_close.center());
    _ = try t.settle(ctx, &app);
    // Terminal 2 is gone; the strip shows Terminal 1 active.
    try std.testing.expectEqual(@as(u32, 1), @backingInt(app.terminals.selected.?));
    try std.testing.expectEqual(null, std.mem.find(u8, t.recorded(), "\"Terminal 2\""));
    const t1 = try drawn(t.recorded(), "text", "\"Terminal 1\"", strip);
    const t1_close = try drawn(t.recorded(), "text", "icon=close", .{
        .x = t1.x + t1.width,
        .y = strip.y,
        .width = 40,
        .height = strip.height,
    });
    try t.click(t1_close.center());
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqual(null, app.terminals.selected);
    try std.testing.expectEqual(null, std.mem.find(u8, t.recorded(), "\"Terminal 1\""));
}

// no reference test: the reference has no dock panels; user decision 12-02 (orchestrator mail
// 8690): the sidebar's dock panel is named "Explorer".
test "dock strip: the sidebar's tab reads Explorer" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try app.dock.move(.views, app.dock.find(.sidebar).leaf, 1);
    app.dock.show(.sidebar);
    _ = try t.settle(ctx, &app);
    const tab = try box(ctx, "dock_tab_sidebar");
    _ = try drawn(t.recorded(), "text", "\"Explorer\"", tab);
    try std.testing.expectEqualStrings("Explorer", dock.Item.sidebar.label());
}

test "right pane: one tab strip holds Diff and terminal tabs with no Views label" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_dock");
    app.terminals.available = true;
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    // Open Terminal 1 from the right panel's "+" launcher.
    try t.click_tag(ctx, "surf_plus");
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "view_terminal");
    _ = try t.settle(ctx, &app);

    // Only one strip exists in the right pane: panel_tabs, never dock_tabs or "Views".
    try std.testing.expectEqual(null, ctx.find_tag("dock_tabs"));
    try std.testing.expectEqual(null, ctx.find_tag("dock_tab_views"));
    try std.testing.expectEqual(null, std.mem.find(u8, t.recorded(), "\"Views\""));
    const strip = try box(ctx, "panel_tabs");
    _ = try drawn(t.recorded(), "text", "\"Diff\"", strip);
    _ = try drawn(t.recorded(), "text", "\"Terminal 1\"", strip);
    const plus = try box(ctx, "surf_plus");
    try std.testing.expect(strip.contains(plus.center()));

    // Open Terminal 2 from "+" at the strip end.
    try t.click_tag(ctx, "surf_plus");
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "view_terminal");
    _ = try t.settle(ctx, &app);

    try std.testing.expectEqual(null, ctx.find_tag("dock_tabs"));
    const strip2 = try box(ctx, "panel_tabs");
    _ = try drawn(t.recorded(), "text", "\"Diff\"", strip2);
    const term1 = try drawn(t.recorded(), "text", "\"Terminal 1\"", strip2);
    const term2 = try drawn(t.recorded(), "text", "\"Terminal 2\"", strip2);
    try std.testing.expect(term1.x < term2.x);
    try std.testing.expectEqual(@as(u32, 2), @backingInt(app.terminals.selected.?));

    // Selecting Terminal 1 shows Terminal 1; selecting Diff shows the diff toolbar.
    try t.click(term1.center());
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqual(@as(u32, 1), @backingInt(app.terminals.selected.?));
    try std.testing.expectEqual(null, ctx.find_tag("diff_toolbar"));

    try t.click_tag(ctx, "panel_tab");
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqual(null, app.terminals.selected);
    try std.testing.expect(ctx.find_tag("diff_toolbar") != null);

    // No "Views" label on the dock item itself.
    try std.testing.expectEqualStrings("Diff", dock.Item.views.label());
}

test "dock panel toggle: header panel buttons hide and restore right Diff and left Search" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try f.app.set_current("s_1");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(std.mem.find(u8, f.t.recorded(), "Send a prompt to start") != null);
    try std.testing.expect(std.mem.find(u8, f.t.recorded(), "\"Diff\"") != null);

    // Hide and restore the right panel from its header toggle button.
    try f.t.click_tag(f.ctx, "toggle_diff");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(std.mem.find(u8, f.t.recorded(), "\"Diff\"") == null);
    try f.t.click_tag(f.ctx, "toggle_diff");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(std.mem.find(u8, f.t.recorded(), "\"Diff\"") != null);

    // Hide and restore the left sidebar from its header toggle button.
    try f.t.click_tag(f.ctx, "toggle_side");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(std.mem.find(u8, f.t.recorded(), "\"Search\"") == null);
    try f.t.click_tag(f.ctx, "toggle_side");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(std.mem.find(u8, f.t.recorded(), "Search") != null);
}

test "chat file link: clicking file:// link in chat opens file in a new tab in the right split" {
    const wire = @import("ymir_client").wire;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    f.app.set_project_root("/proj");
    try f.app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try f.app.set_current("s_1");
    // Hide the right split before clicking the chat link.
    if (f.app.panels.shown(.right)) f.app.panels.toggle(.right);
    const snap_json =
        \\{"snapshot_seq":1,"session":{"id":"s_1","status":"idle","last_seq":1},
        \\"items":[{"id":"a1","kind":"agent_message","status":"completed",
        \\"data":{"text":"Check [agent.zig](file:///proj/server/agent.zig#L2299-L2370) now."}}]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena,
        snap_json,
        .{ .ignore_unknown_fields = true },
    );
    try f.app.timeline.load(arena, parsed);
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(!f.app.panels.shown(.right));

    const link_box = try drawn(f.t.recorded(), "text", "\"agent.zig\"", null);
    try f.t.click(link_box.center());
    _ = try f.t.settle(f.ctx, &f.app);

    try std.testing.expect(f.app.panels.shown(.right));
    try std.testing.expect(f.app.diff.file_shown);
    try std.testing.expectEqualStrings("server/agent.zig", f.app.files.open_path() orelse "");
    try std.testing.expectEqual(@as(?u32, 2299), f.app.files.reveal_line);
    const strip = try box(f.ctx, "panel_tabs");
    _ = try drawn(f.t.recorded(), "text", "\"Diff\"", strip);
    _ = try drawn(f.t.recorded(), "text", "\"agent.zig\"", strip);
}

test "dock strip: Files tree opens file in separate dock tab with FileIcon and keeps + and expand" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try f.app.set_current("s_1");
    f.app.files.receive(&.{ "README.md", "src/main.zig" });
    _ = try f.t.settle(f.ctx, &f.app);

    // Open Files from the right pane's "+" launcher.
    try f.t.click_tag(f.ctx, "surf_plus");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "view_files");
    _ = try f.t.settle(f.ctx, &f.app);

    // Dock strip has Files, "+", and expand; no duplicate panel_tabs strip.
    try std.testing.expect(f.ctx.find_tag("dock_tab_files") != null);
    try std.testing.expect(f.ctx.find_tag("surf_plus") != null);
    try std.testing.expect(f.ctx.find_tag("panel_max") != null);
    try std.testing.expectEqual(null, f.ctx.find_tag("panel_tabs"));

    // Expand the src folder (if collapsed) and click main.zig in the Files tree.
    const zig_text = drawn(f.t.recorded(), "text", "\"main.zig\"", null) catch blk: {
        const src_folder = try drawn(f.t.recorded(), "text", "\"src\"", null);
        try f.t.click(src_folder.center());
        _ = try f.t.settle(f.ctx, &f.app);
        break :blk try drawn(f.t.recorded(), "text", "\"main.zig\"", null);
    };
    try f.t.click(zig_text.center());
    _ = try f.t.settle(f.ctx, &f.app);

    // A dedicated .file dock tab opens beside .files in the same leaf with basename + FileIcon.zig.
    const files_place = f.app.dock.find_opt(.files) orelse return error.MissingFilesTab;
    const file_place = f.app.dock.find_opt(.file) orelse return error.MissingFileTab;
    try std.testing.expectEqual(files_place.leaf, file_place.leaf);
    const file_tab = try box(f.ctx, "dock_tab_file");
    _ = try drawn(f.t.recorded(), "text", "\"main.zig\"", file_tab);
    try std.testing.expectError(
        error.NotDrawn,
        drawn(f.t.recorded(), "text", "\"File\"", file_tab),
    );
    const frame = try ui.renderer.run_frame(f.ctx, &f.t, &f.app);
    var saw_zig_icon = false;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        if (!file_tab.contains(cmd.box.center())) continue;
        const data = frame.user_data(cmd) orelse continue;
        if (data.file_icon == .zig) saw_zig_icon = true;
    }
    try std.testing.expect(saw_zig_icon);

    // "+" and expand remain visible while viewing the opened file, and expand/restore work.
    try std.testing.expect(f.ctx.find_tag("surf_plus") != null);
    try std.testing.expect(f.ctx.find_tag("panel_max") != null);
    try f.t.click_tag(f.ctx, "panel_max");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.app.panel_maxed);
    try std.testing.expect(f.ctx.find_tag("panel_restore") != null);
    try f.t.click_tag(f.ctx, "panel_restore");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(!f.app.panel_maxed);

    // Clicking Files shows the Files tree (never hijacked by open_len) while File tab stays open.
    try f.t.click_tag(f.ctx, "dock_tab_files");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("files_refresh") != null);
    try std.testing.expect(f.ctx.find_tag("dock_tab_file") != null);

    // Switching to Diff keeps one dock strip and suppresses duplicate panel_tabs.
    try f.t.click_tag(f.ctx, "dock_tab_views");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("diff_toolbar") != null);
    try std.testing.expectEqual(null, f.ctx.find_tag("panel_tabs"));
    try std.testing.expect(f.ctx.find_tag("surf_plus") != null);
    try std.testing.expect(f.ctx.find_tag("panel_max") != null);

    // Closing Files keeps the File dock tab coherent with no resurrected open_file_tab.
    try f.t.click_tag(f.ctx, "dock_close_files");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.dock.find_opt(.files));
    try std.testing.expect(f.app.dock.find_opt(.file) != null);
    try std.testing.expectEqual(null, f.ctx.find_tag("open_file_tab"));

    // Closing the File dock tab closes app.files and leaves only Diff without a hidden file tab.
    try f.t.click_tag(f.ctx, "dock_close_file");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.dock.find_opt(.file));
    try std.testing.expectEqual(null, f.app.files.open_path());
    try std.testing.expectEqual(null, f.ctx.find_tag("open_file_tab"));
    try std.testing.expect(f.ctx.find_tag("surf_plus") != null);
    try std.testing.expect(f.ctx.find_tag("panel_max") != null);
}

test "dock strip: terminal tab stays visible when views shares a leaf and Diff returns to Diff" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try f.app.set_current("s_1");
    f.app.terminals.available = true;
    f.app.files.receive(&.{"src/main.zig"});
    _ = try f.t.settle(f.ctx, &f.app);

    // Dock Files alongside views, then open Terminal via "+".
    try f.t.click_tag(f.ctx, "surf_plus");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "view_files");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "surf_plus");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "view_terminal");
    _ = try f.t.settle(f.ctx, &f.app);

    // Single dock strip renders Terminal 1 with its close button while Terminal is active.
    try std.testing.expect(f.app.terminals.selected != null);
    try std.testing.expect(f.ctx.find_tag("dock_tabs") != null);
    try std.testing.expectEqual(null, f.ctx.find_tag("panel_tabs"));
    const term_tab = try box(f.ctx, "terminal_tab");
    _ = try drawn(f.t.recorded(), "text", "\"Terminal 1\"", term_tab);
    try std.testing.expect(f.ctx.find_tag("terminal_close") != null);
    try std.testing.expectEqual(null, f.ctx.find_tag("diff_toolbar"));

    // Clicking Diff clears terminals.selected and returns to Diff while Terminal tab stays open.
    try f.t.click_tag(f.ctx, "dock_tab_views");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.terminals.selected);
    try std.testing.expect(f.ctx.find_tag("diff_toolbar") != null);
    try std.testing.expect(f.ctx.find_tag("terminal_tab") != null);

    // Clicking Terminal 1 returns to Terminal, and clicking its × closes it back to Diff.
    try f.t.click_tag(f.ctx, "terminal_tab");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.app.terminals.selected != null);
    try std.testing.expectEqual(null, f.ctx.find_tag("diff_toolbar"));
    try f.t.click_tag(f.ctx, "terminal_close");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.terminals.selected);
    try std.testing.expectEqual(null, f.ctx.find_tag("terminal_tab"));
    try std.testing.expect(f.ctx.find_tag("diff_toolbar") != null);
}

test "dock strip: opening Files promotes an open file and keeps Diff and close coherent" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try f.app.set_current("s_1");
    f.app.files.receive(&.{"src/main.zig"});
    _ = try f.t.settle(f.ctx, &f.app);

    // Open a file before Files is docked so app.diff.file_shown starts true in panel_strip.
    try std.testing.expect(f.app.files.open(.{ .path = "src/main.zig" }));
    f.app.show_file();
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.app.diff.file_shown);
    try std.testing.expect(f.ctx.find_tag("open_file_tab") != null);

    // Opening Files via "+" promotes the open file to dock.Item.file and clears file_shown.
    try f.t.click_tag(f.ctx, "surf_plus");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "view_files");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(!f.app.diff.file_shown);
    const files_place = f.app.dock.find_opt(.files) orelse return error.MissingFilesTab;
    const file_place = f.app.dock.find_opt(.file) orelse return error.MissingFileTab;
    try std.testing.expectEqual(files_place.leaf, file_place.leaf);
    try std.testing.expectEqual(null, f.ctx.find_tag("open_file_tab"));

    // Clicking Diff shows Diff, never the file preview.
    try f.t.click_tag(f.ctx, "dock_tab_views");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.ctx.find_tag("diff_toolbar") != null);

    // Closing Files must not resurrect open_file_tab; closing File clears open_path cleanly.
    try f.t.click_tag(f.ctx, "dock_close_files");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.dock.find_opt(.files));
    try std.testing.expect(f.app.dock.find_opt(.file) != null);
    try std.testing.expectEqual(null, f.ctx.find_tag("open_file_tab"));
    try f.t.click_tag(f.ctx, "dock_close_file");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.dock.find_opt(.file));
    try std.testing.expectEqual(null, f.app.files.open_path());
    try std.testing.expectEqual(null, f.ctx.find_tag("open_file_tab"));
}

test "dock strip: switching to a session with no open file closes the File dock tab" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.set_sessions(&.{
        .{ .id = "s_1", .title = "One", .status = .idle },
        .{ .id = "s_2", .title = "Two", .status = .idle },
    });
    try f.app.set_current("s_1");
    f.app.files.receive(&.{"src/main.zig"});
    _ = try f.t.settle(f.ctx, &f.app);

    try f.t.click_tag(f.ctx, "surf_plus");
    _ = try f.t.settle(f.ctx, &f.app);
    try f.t.click_tag(f.ctx, "view_files");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.app.files.open(.{ .path = "src/main.zig" }));
    f.app.show_file();
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expect(f.app.dock.find_opt(.file) != null);

    try f.app.set_current("s_2");
    _ = try f.t.settle(f.ctx, &f.app);
    try std.testing.expectEqual(null, f.app.dock.find_opt(.file));
    try std.testing.expectEqual(null, f.ctx.find_tag("dock_tab_file"));
}
