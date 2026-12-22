const std = @import("std");
const ui = @import("titan");
const ymir_client = @import("ymir_client");
const App = @import("../../app.zig").App;
const Testing = ui.testing.Testing;
const gpa = std.testing.allocator;

fn gesture(t: *Testing, from: ui.event.Point, to: ui.event.Point) !void {
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try t.push(.{ .motion = .{ .position = to, .button = .left } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
}

// no reference test: git grep -n -i -E 'reorder|tab_drag|drag' a0301b53d -- 'src/gui/*test*'
test "popup drag: the subagent strip reorders on release within the pinned group" {
    const metrics_cases = [_]ui.Metrics{
        .cells(180, 40),
        .pixels(.{ .width = 1480, .height = 720 }, 1),
    };
    for (metrics_cases) |metrics| {
        var app: App = .init(gpa);
        defer app.deinit();
        const ctx = try ui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        try app.set_current("s_1");
        for ([_][]const u8{ "alpha", "bravo", "preview" }, 0..) |label, i| {
            try app.subagents.update(.{ .session = label, .state = "running" });
            app.open_subagent(@intCast(i));
            if (i < 2) app.toggle_subagent_tab_pin(@intCast(i));
        }
        // The preview stays active: leaving it would close it (user decision 2026-12-02).
        _ = try t.settle(ctx, &app);
        const from = try Testing.center_of(ctx, "subagent_tab_0");
        const to = try Testing.center_of(ctx, "subagent_tab_2");
        try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
        try t.push(.{ .motion = .{ .button = .left, .position = to } });
        _ = try ui.renderer.run_frame(ctx, &t, &app);
        try std.testing.expect(ctx.find_tag("tab_insertion") != null);
        try std.testing.expectEqualStrings("alpha", app.subagent_tab_id(0));
        try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
        _ = try t.settle(ctx, &app);
        try std.testing.expectEqualStrings("alpha", app.subagent_tab_id(1));
        try std.testing.expectEqualStrings("preview", app.subagent_tab_id(2));
        try std.testing.expectEqual(2, app.active_subagent_tab().?);
        // A complete reverse drag in one event batch uses the same release slot.
        const last = try Testing.center_of(ctx, "subagent_tab_1");
        const first = ctx.box_of(ctx.find_tag("subagent_tab_0").?).?;
        try gesture(&t, last, .{ .x = first.x, .y = first.center().y });
        _ = try t.settle(ctx, &app);
        try std.testing.expectEqualStrings("alpha", app.subagent_tab_id(0));
        try std.testing.expectEqualStrings("bravo", app.subagent_tab_id(1));
        try std.testing.expectEqual(2, app.active_subagent_tab().?);
    }
}

// no reference test: the user asked on 2026-12-02 that leaving an unpinned tab closes it, so
//   this setup has no preview tab; the active tab follows its subagent through the drag.
test "popup drag: the active pinned tab keeps its subagent when a drag moves it" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    try app.set_current("s_1");
    for ([_][]const u8{ "alpha", "bravo", "charlie" }, 0..) |label, i| {
        try app.subagents.update(.{ .session = label, .state = "running" });
        app.open_subagent(@intCast(i));
        app.toggle_subagent_tab_pin(@intCast(i));
    }
    app.activate_subagent_tab(1);
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqual(1, app.active_subagent_tab().?);
    const from = try Testing.center_of(ctx, "subagent_tab_0");
    const to = try Testing.center_of(ctx, "subagent_tab_2");
    try gesture(&t, from, to);
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqualStrings("bravo", app.subagent_tab_id(0));
    try std.testing.expectEqual(0, app.active_subagent_tab().?);
}

// no reference test: the Odin app caps the panel at DIFF_MAX 800 (src/gui/app_layout.odin:23);
// the user asked on 2026-12-05 that it grows to the window minus the center's minimum.
test "popup drag: the right splitter widens the Diff panel past 800 up to the center minimum" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("main");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1800, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const panel = ctx.box_of(ctx.find_tag("right_card").?).?;
    try std.testing.expectEqual(540, panel.width);
    const right: ui.event.Point = .{ .x = panel.x - 1, .y = 100 };
    try gesture(&t, right, .{ .x = right.x - 500, .y = right.y });
    _ = try t.settle(ctx, &app);
    const wide = ctx.box_of(ctx.find_tag("right_card").?).?;
    try std.testing.expectEqual(1040, wide.width);
    try std.testing.expectEqual(1040, app.panels.right_w);
    // Past the limit, the center keeps its 300: 1800 - 4 gaps of 2 - sidebar 256 - 300.
    const edge: ui.event.Point = .{ .x = wide.x - 1, .y = 100 };
    try gesture(&t, edge, .{ .x = 10, .y = edge.y });
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqual(1236, ctx.box_of(ctx.find_tag("right_card").?).?.width);
}

test "popup drag: pixel splitters grow the sidebar and shrink the right pane" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("main");
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const sidebar = ctx.box_of(ctx.find_tag("sidebar_card").?).?;
    const left: ui.event.Point = .{ .x = sidebar.x + sidebar.width + 1, .y = 100 };
    try t.push(.{ .motion = .{ .position = left } });
    _ = try t.settle(ctx, &app);
    try std.testing.expectEqual(.resize_horizontal, ctx.extras.pointer);
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = left } });
    const end: ui.event.Point = .{ .x = left.x + 20, .y = left.y };
    try t.push(.{ .motion = .{ .button = .left, .position = end } });
    _ = try ui.renderer.run_frame(ctx, &t, &app);
    try std.testing.expectEqual(.resize_horizontal, ctx.extras.pointer);
    try std.testing.expect(ctx.capture != .none);
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
    _ = try t.settle(ctx, &app);
    const resized = ctx.box_of(ctx.find_tag("sidebar_card").?).?;
    try std.testing.expectEqual(sidebar.width + 20, resized.width);
    try std.testing.expectEqual(resized.width, app.panels.sidebar_w);
    const panel = ctx.box_of(ctx.find_tag("right_card").?).?;
    const right: ui.event.Point = .{ .x = panel.x - 1, .y = 100 };
    try gesture(&t, right, .{ .x = right.x + 40, .y = right.y });
    _ = try t.settle(ctx, &app);
    const right_width = ctx.box_of(ctx.find_tag("right_card").?).?.width;
    try std.testing.expectEqual(panel.width - 40, right_width);
    try std.testing.expectEqual(right_width, app.panels.right_w);
    try std.testing.expectEqual(ui.Id.none, ctx.capture);
}

test "popup drag: pixel splitters win over timeline selection on shared card edges" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snapshot = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Snapshot,
        arena,
        \\{"snapshot_seq":1,"session":{"id":"main","status":"idle","last_seq":1},
        \\"items":[{"id":"u1","kind":"user_message","status":"completed",
        \\"data":{"text":"Split the work"}}]}
    ,
        .{ .ignore_unknown_fields = true },
    );
    try app.set_current("main");
    try app.timeline.load(arena, snapshot);
    _ = try t.settle(ctx, &app);

    const sidebar = ctx.box_of(ctx.find_tag("sidebar_card").?).?;
    // x = 260 sits on the right half of the left splitter grip and the timeline card's left edge.
    const left_edge: ui.event.Point = .{ .x = sidebar.x + sidebar.width + 2, .y = 300 };
    try t.push(.{ .motion = .{ .position = left_edge } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = left_edge } });
    _ = try t.settle(ctx, &app);
    try t.push(.{ .motion = .{
        .button = .left,
        .position = .{ .x = left_edge.x + 220, .y = left_edge.y },
    } });
    _ = try t.settle(ctx, &app);
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = left_edge.x + 220, .y = left_edge.y },
    } });
    _ = try t.settle(ctx, &app);
    const widened = ctx.box_of(ctx.find_tag("sidebar_card").?).?;
    try std.testing.expectEqual(sidebar.width + 220, widened.width);
    try std.testing.expectEqual(widened.width, app.panels.sidebar_w);
    try std.testing.expectEqual(null, app.view.selection.anchor);

    const panel = ctx.box_of(ctx.find_tag("right_card").?).?;
    // The left half of the right splitter grip overlaps the timeline card's right edge.
    const right_edge: ui.event.Point = .{ .x = panel.x - 3, .y = 300 };
    try gesture(&t, right_edge, .{ .x = right_edge.x - 40, .y = right_edge.y });
    _ = try t.settle(ctx, &app);
    const right_width = ctx.box_of(ctx.find_tag("right_card").?).?.width;
    try std.testing.expectEqual(panel.width + 40, right_width);
    try std.testing.expectEqual(null, app.view.selection.anchor);
}
