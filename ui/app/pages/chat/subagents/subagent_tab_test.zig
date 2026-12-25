//! The subagent tab rules: a tab opens only when the user selects its subagent, leaving an
//! unpinned tab closes it, and each role shows its own icon.
const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const App = @import("../../../app.zig").App;
const T = std.testing;
const gpa = T.allocator;
const Testing = titan.testing.Testing;
const timeline_view = @import("../timeline/timeline_view.zig");
const Icon = titan.command.Icon;
const subagent_tabs = @import("subagent_tabs.zig");
const link = @import("../../../services/link.zig");
const queue_link = @import("../composer/queue_link.zig");

/// The icons drawn inside the box of `tag`, in draw order; at most `out.len`.
fn icons_in(ctx: *titan.Context, tag: []const u8, out: []Icon) ![]Icon {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    var count: usize = 0;
    for (ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        if (data.icon == .none) continue;
        const center: titan.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (!box.contains(center)) continue;
        if (count == out.len) return error.TooManyIcons;
        out[count] = data.icon;
        count += 1;
    }
    return out[0..count];
}

/// Whether a text drawn inside the box of `tag` is `wanted`; its box when it is.
fn text_in(ctx: *titan.Context, tag: []const u8, wanted: []const u8) !?titan.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    for (ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (!box.contains(c.box.center())) continue;
        if (std.mem.eql(u8, ctx.event_text(c.kind.text.text), wanted)) return c.box;
    }
    return null;
}

test "subagent bar: the center header shows the subagent's model and state" {
    const cases = [_]struct { state: []const u8, caption: []const u8 }{
        .{ .state = "running", .caption = "Running" },
        .{ .state = "done", .caption = "Done" },
        .{ .state = "failed", .caption = "Failed" },
    };
    for (cases) |case| {
        var app: App = .init(gpa);
        defer app.deinit();
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
        defer t.deinit();
        try app.set_current("root");
        try app.update_subagent(.{
            .session = "w_1",
            .name = "Reviewer",
            .state = case.state,
            .model = "anthropic/claude-sonnet-5-5",
        });
        app.open_subagent(0);
        _ = try t.settle(ctx, &app);
        const title = ctx.box_of(ctx.find_tag("subagent_bar_title") orelse
            return error.TagNotFound) orelse return error.TagNotFound;
        const model = try text_in(ctx, "subagent_bar", "anthropic/claude-sonnet-5-5") orelse
            return error.ModelNotShown;
        const state = try text_in(ctx, "subagent_bar", case.caption) orelse
            return error.StateNotShown;
        // Both sit in the title's row, after the title.
        try T.expect(title.contains(model.center()));
        try T.expect(title.contains(state.center()));
        try T.expect(model.x < state.x);
    }
}

test "subagent tab: the active command shows elapsed seconds and clears on completion" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_current("root");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const run = try std.json.parseFromSliceLeaky(client.wire.SubagentInfo, arena.allocator(),
        \\{"session":"w_run","state":"running","activity":"tool",
        \\ "running_tool":{"call":"zig build","since_ms":10000}}
    , .{ .ignore_unknown_fields = true });
    try app.update_subagent(run);
    app.open_subagent(0);
    app.wall_ms = 52_000;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "42s · zig build") != null);
    app.wall_ms += 1000;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "43s · zig build") != null);
    try app.update_subagent(.{ .session = "w_run", .state = "running" });
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "zig build") == null);
}

/// Whether a text command inside the box of `tag` draws `text` whole.
fn drawn_in(ctx: *titan.Context, tag: []const u8, text: []const u8) !bool {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    for (ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (!std.mem.eql(u8, text, ctx.event_text(c.kind.text.text))) continue;
        const center: titan.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (box.contains(center)) return true;
    }
    return false;
}

/// Whether a text command inside the box of `tag` starts with `prefix`.
fn drawn_prefix_in(ctx: *titan.Context, tag: []const u8, prefix: []const u8) !bool {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    for (ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (!std.mem.startsWith(u8, ctx.event_text(c.kind.text.text), prefix)) continue;
        const center: titan.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (box.contains(center)) return true;
    }
    return false;
}

fn update_from_json(app: *App, json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const row = try std.json.parseFromSliceLeaky(
        client.wire.SubagentInfo,
        arena.allocator(),
        json,
        options,
    );
    try app.update_subagent(row);
}

// no reference test: subagent row and tab say what happens now and the step.
test "subagent tab: the row and the bar say what happens now and the step" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    const plan =
        \\"step":2,"plan":4,"plan_summary":{"id":4,"title":"Workflow",
        \\"step_title":"Build the subagent bar","steps_total":3,"steps_done":1}
    ;
    try update_from_json(
        &app,
        "{\"session\":\"w_step\",\"state\":\"running\",\"activity\":\"tool\"," ++
            "\"running_tool\":{\"call\":\"zig build\",\"since_ms\":10000}," ++
            plan ++ "}",
    );
    app.open_subagent(0);
    app.wall_ms = 52_000;
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "child_0_0", "42s · zig build"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "42s · zig build"));
    const detail = "Step 2: Build the subagent bar";
    try T.expect(try drawn_in(ctx, "subagent_bar", detail));
    try T.expect(std.mem.find(u8, t.recorded(), "Net ") == null);
    // The sidebar row also shows the step detail (ellipsized to the sidebar width).
    try T.expect(try drawn_prefix_in(ctx, "child_0_0", "Step 2: Build"));

    // A subagent that waits names what holds it, or what it waits on.
    try update_from_json(
        &app,
        "{\"session\":\"w_step\",\"state\":\"sleeping\",\"held_by\":\"lock\"," ++
            "\"held_reason\":\"a claim\"," ++ plan ++ "}",
    );
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "child_0_0", "Waiting · a claim"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Waiting · a claim"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Step 2: Build the subagent bar"));

    try update_from_json(&app, "{\"session\":\"w_step\",\"state\":\"sleeping\"," ++
        "\"reason\":\"waiting_subagent\"}");
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_prefix_in(ctx, "child_0_0", "Waiting on a sub"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Waiting on a subagent"));

    try update_from_json(&app, "{\"session\":\"w_step\",\"state\":\"queued\"," ++
        "\"held_by\":\"global\",\"held_reason\":\"the limit\"}");
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "child_0_0", "Queued · the limit"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Queued · the limit"));

    // A blocked report names its reason when present, and falls back when empty.
    try update_from_json(&app, "{\"session\":\"w_step\",\"state\":\"done\"," ++
        "\"reason\":\"reported_blocked\",\"result\":\"no key\"}");
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "child_0_0", "Blocked · no key"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Blocked · no key"));

    try update_from_json(&app, "{\"session\":\"w_step\",\"state\":\"done\"," ++
        "\"reason\":\"reported_blocked\"}");
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_prefix_in(ctx, "child_0_0", "Done · Reported"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Done · Reported blocked"));

    // A done report with issues names the issues state.
    try update_from_json(&app, "{\"session\":\"w_step\",\"state\":\"done\",\"reason\":\"issues\"}");
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "child_0_0", "Done · Issues"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Done · Issues"));
}

fn has(icons: []const Icon, icon: Icon) bool {
    return std.mem.findScalar(Icon, icons, icon) != null;
}

// no reference test: the user asked on 2026-12-02 that a subagent tab opens only on selection;
// the reference opens running subagents by themselves (src/gui/app_subagents.odin, wtab_adopt).
test "view keep: a pending diff stays with its subagent" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    app.open_subagent(0);
    app.diff.pick = .changes;
    try app.diff.load(&.{.{ .path = "file" }}, "", "");
    app.diff.files[0].open = false;
    app.diff.body.first = 3;
    app.open_subagent(1);
    try app.diff.load(&.{.{ .path = "other" }}, "", "");
    app.diff.files[0].open = true;
    app.open_subagent(0);
    // Leave before A's asynchronous diff arrives. B's files still occupy the renderer.
    app.open_subagent(1);
    app.open_subagent(0);
    try app.diff.load(&.{.{ .path = "file" }}, "", "");
    app.put_diff_keep();
    try T.expect(!app.diff.files[0].open);
    try T.expectEqual(3, app.diff.body.first);
}

test "view keep: subagent scroll" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    app.open_subagent(0);
    app.subagent_view.last_first = 33;
    app.subagent_view.away = true;
    app.open_subagent(1);
    app.subagent_view.last_first = 5;
    app.open_subagent(0);
    try T.expectEqual(33, app.subagent_view.last_first);
}

test "view keep: subagent find" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    app.open_subagent(0);
    app.subagent_view.find.len = 1;
    app.subagent_view.find.query[0] = 'a';
    app.open_subagent(1);
    app.subagent_view.find.query[0] = 'b';
    app.open_subagent(0);
    try T.expectEqualStrings("a", app.subagent_view.find.query[0..app.subagent_view.find.len]);
}

test "view keep: subagent diff query" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    app.open_subagent(0);
    app.diff.find.query[0] = 'a';
    app.diff.find.len = 1;
    app.open_subagent(1);
    app.diff.find.query[0] = 'b';
    app.diff.find.len = 1;
    app.open_subagent(0);
    try T.expectEqualStrings("a", app.diff.find.query[0..app.diff.find.len]);
}

test "view keep: restore the right dock stack by panel identity" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    const right = app.dock.find(.views).leaf;
    app.open_subagent(0);
    app.dock_open(.files, right);
    app.open_subagent(1);
    app.dock_open(.plan, right);
    app.open_subagent(0);
    const leaf = app.dock.leaf(right) orelse return error.NoRightLeaf;
    try T.expectEqual(.files, leaf.shown());
}

test "view keep: subagent folds" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    app.open_subagent(0);
    app.subagent_view.set_open(3, true);
    app.open_subagent(1);
    app.subagent_view.set_open(3, false);
    app.open_subagent(0);
    try T.expect(app.subagent_view.open.isSet(3));
}

test "view keep: working timer survives tab switches and resets on a new turn" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 30));
    defer t.deinit();
    t.frame_ms = 0;

    try app.set_sessions(&.{.{ .id = "root", .status = .running }});
    try app.set_current("root");
    try app.timeline.load(arena.allocator(), .{
        .snapshot_seq = 1,
        .session = .{ .id = "root", .status = .running, .last_seq = 1 },
        .turn = .{ .id = "t_1", .status = .running },
    });
    try app.update_subagent(.{ .session = "w_1", .state = "running", .name = "subagent" });

    // Main draws first at t = 1s -> "Working for 0:00", anchored at 1000 ms.
    t.clock_ms = 1_000;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Working for 0:00") != null);

    // Switch to subagent tab at t = 12s, load a cached subagent timeline running turn t_w1.
    t.clock_ms = 12_000;
    app.open_subagent(0);
    try app.subagent_timeline.load(arena.allocator(), .{
        .snapshot_seq = 1,
        .session = .{ .id = "w_1", .status = .running, .last_seq = 1 },
        .turn = .{ .id = "t_w1", .status = .running },
    });
    app.set_subagent_load("w_1", .ready);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Working for 0:00") != null);

    // Return to Main at t = 16s -> elapsed must still be 15s (not reset to 0:00).
    t.clock_ms = 16_000;
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Working for 0:15") != null);

    // Return to cached Subagent at t = 20s -> elapsed must still be 8s (since 12s).
    t.clock_ms = 20_000;
    app.open_subagent(0);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Working for 0:08") != null);

    // While away on the subagent tab, Main starts a brand new turn t_2.
    try app.timeline.load(arena.allocator(), .{
        .snapshot_seq = 2,
        .session = .{ .id = "root", .status = .running, .last_seq = 2 },
        .turn = .{ .id = "t_2", .status = .running },
    });
    t.clock_ms = 25_000;
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Working for 0:00") != null);

    // Completing t_2 clears the working line and timer.
    app.timeline.turn_status = .completed;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Working for") == null);
    try T.expectEqual(@as(?u64, null), app.view.working_since_ms);
}

test "view keep: main and subagent scroll positions do not leak across tab switches" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Build a long Main transcript (60 messages -> vertical scrollbar active).
    var main_items: [60]client.wire.Item = undefined;
    for (&main_items, 0..) |*it, i| {
        const id = try std.fmt.allocPrint(alloc, "m_{d}", .{i});
        const text = try std.fmt.allocPrint(
            alloc,
            "Main message {d} with enough text to wrap onto multiple lines in the chat.",
            .{i},
        );
        it.* = .{
            .id = id,
            .kind = if (i % 2 == 0) .user_message else .agent_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                std.json.Value,
                alloc,
                try std.fmt.allocPrint(alloc, "{{\"text\":\"{s}\"}}", .{text}),
                .{},
            ),
        };
    }
    const subagent_items = [_]client.wire.Item{.{
        .id = "w_m0",
        .kind = .agent_message,
        .status = .completed,
        .data = try std.json.parseFromSliceLeaky(
            std.json.Value,
            alloc,
            "{\"text\":\"Short subagent output.\"}",
            .{},
        ),
    }};

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "root", .status = .idle, .last_seq = 1 },
        .items = &main_items,
    });
    try app.update_subagent(.{ .session = "w_1", .state = "done", .name = "sub" });

    // 1. Main starts at the bottom with a vertical scrollbar.
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.has_vbar);
    try T.expect(app.view.last_first > 20);
    const bottom_first = app.view.last_first;

    // Clicking a message in Main sets cursor_pointed=true while still at the bottom (away=false).
    app.view.cursor = 58;
    app.view.cursor_pointed = true;
    _ = try t.settle(ctx, &app);
    try T.expectEqual(bottom_first, app.view.last_first);

    // Switch to a short subagent tab (scroll clamps to 0), then return to Main.
    app.open_subagent(0);
    try app.subagent_timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "w_1", .status = .idle, .last_seq = 1 },
        .items = &subagent_items,
    });
    app.set_subagent_load("w_1", .ready);
    _ = try t.settle(ctx, &app);
    try T.expectEqual(@as(u32, 0), app.subagent_view.last_first);

    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try T.expectEqual(bottom_first, app.view.last_first);

    // 2. Main scrolled to a mid-chat position (away=true) keeps that exact line after round-trip.
    app.view.cursor = null;
    app.view.cursor_pointed = false;
    const mid_first = bottom_first / 2;
    app.view.away = true;
    app.view.last_first = mid_first;
    app.view.restore_top = true;
    _ = try t.settle(ctx, &app);
    const settled_mid = app.view.last_first;
    try T.expectEqual(mid_first, settled_mid);

    app.open_subagent(0);
    _ = try t.settle(ctx, &app);
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try T.expectEqual(settled_mid, app.view.last_first);
}

test "view keep: subagent terminal" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    app.open_subagent(0);
    try app.terminals.open();
    const first = app.terminals.selected;
    app.open_subagent(1);
    try app.terminals.open();
    app.open_subagent(0);
    try T.expectEqual(first, app.terminals.selected);
}

test "view keep: subagent right surface" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "a", .state = "running" });
    try app.update_subagent(.{ .session = "b", .state = "running" });
    app.open_subagent(0);
    app.diff.surface = .files;
    app.open_subagent(1);
    app.diff.surface = .plan;
    app.open_subagent(0);
    try T.expectEqual(.files, app.diff.surface);
    try app.set_current("other");
    try app.set_current("root");
    try T.expectEqual(.diff, app.diff.surface);
}

test "subagent tab rules: a running subagent opens no tab until the user selects it" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try T.expect(!app.load_subagents(&.{.{ .session = "w_run", .state = "running" }}));
    try T.expectEqual(0, app.subagent_tab_count());
    try app.update_subagent(.{ .session = "w_run", .state = "running" });
    try app.update_subagent(.{ .session = "w_new", .state = "running" });
    try T.expectEqual(0, app.subagent_tab_count());
    app.open_subagent(1);
    try T.expectEqual(1, app.subagent_tab_count());
    try T.expectEqualStrings("w_new", app.subagent_tab_id(0));
}

// no reference test: the user asked on 2026-12-02 that leaving an unpinned subagent tab closes
// it; the reference keeps the preview tab (src/gui/app_tabs.odin, center_tab_go).
test "subagent tab rules: leaving an unpinned tab closes it, a pinned tab stays" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "w_a", .state = "running" });
    try app.update_subagent(.{ .session = "w_b", .state = "done" });
    // Back to Main closes the unpinned tab.
    app.open_subagent(0);
    try T.expectEqual(1, app.subagent_tab_count());
    app.activate_subagent_tab(null);
    try T.expectEqual(0, app.subagent_tab_count());
    // A pinned tab stays when the user goes back to Main.
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.activate_subagent_tab(null);
    try T.expectEqual(1, app.subagent_tab_count());
    try T.expect(app.subagent_tab_pinned(0));
    // Going from an unpinned tab to another tab closes the unpinned one.
    app.open_subagent(1);
    try T.expectEqual(2, app.subagent_tab_count());
    try T.expectEqual(1, app.active_subagent_tab());
    app.activate_subagent_tab(0);
    try T.expectEqual(1, app.subagent_tab_count());
    try T.expectEqualStrings("w_a", app.subagent_tab_id(0));
    try T.expectEqual(0, app.active_subagent_tab());
    // Going from a pinned tab to another subagent keeps the pinned tab.
    app.open_subagent(1);
    try T.expectEqual(2, app.subagent_tab_count());
    try T.expect(app.subagent_tab_pinned(0));
    try T.expectEqualStrings("w_b", app.subagent_tab_id(app.active_subagent_tab().?));
}

// no reference test: lesson 206 (sidebar-role-icons), user decisions 2026-12-04: orchestrator
// diamond, subagent square, reviewer circle, oracle triangle.
test "subagent tab rules: each role shows its own icon in its tab and its sidebar row" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const rows = try std.json.parseFromSliceLeaky(
        []client.wire.SubagentInfo,
        arena.allocator(),
        \\[{"session":"w_plain","state":"running","role":"subagent"},
        \\ {"session":"w_sup","state":"running","agent":"subagent","role":"orchestrator"},
        \\ {"session":"w_oracle","state":"running","role":"oracle"},
        \\ {"session":"w_review","state":"running","role":"reviewer"}]
    ,
        .{},
    );
    try T.expect(!app.load_subagents(rows));
    for (0..4) |i| {
        app.open_subagent(@intCast(i));
        app.toggle_subagent_tab_pin(@intCast(i));
    }
    _ = try t.settle(ctx, &app);
    var buffer: [64]Icon = undefined;
    // Tabs: each role its icon.
    const plain_tab = try icons_in(ctx, "subagent_tab_0", &buffer);
    try T.expect(has(plain_tab, .square));
    try T.expect(!has(plain_tab, .diamond));
    try T.expect(has(try icons_in(ctx, "subagent_tab_1", &buffer), .diamond));
    try T.expect(has(try icons_in(ctx, "subagent_tab_2", &buffer), .triangle));
    try T.expect(has(try icons_in(ctx, "subagent_tab_3", &buffer), .circle));
    // Sidebar rows: the role icon is the row's only icon; no arrow is left.
    try T.expectEqualSlices(Icon, &.{.square}, try icons_in(ctx, "child_0_0", &buffer));
    try T.expectEqualSlices(Icon, &.{.diamond}, try icons_in(ctx, "child_0_1", &buffer));
    try T.expectEqualSlices(Icon, &.{.triangle}, try icons_in(ctx, "child_0_2", &buffer));
    try T.expectEqualSlices(Icon, &.{.circle}, try icons_in(ctx, "child_0_3", &buffer));
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04.
test "subagent tab rules: the row's activity line has no kind icon and no raw JSON" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    try update_from_json(
        &app,
        "{\"session\":\"w_build\",\"state\":\"running\",\"activity\":\"tool\"," ++
            "\"running_tool\":{\"call\":\"{\\\"command\\\":\\\"zig build -Dgui\\\"}\"," ++
            "\"since_ms\":10000}}",
    );
    app.open_subagent(0);
    app.wall_ms = 83_000;
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "subagent_bar", "73s · zig build -Dgui"));
    try T.expect(try drawn_prefix_in(ctx, "child_0_0", "73s · zig build"));
    try T.expect(!try drawn_prefix_in(ctx, "child_0_0", "73s · {"));
    // The role icon is the row's only icon: no activity icon before the line.
    var buffer: [64]Icon = undefined;
    try T.expectEqualSlices(Icon, &.{.square}, try icons_in(ctx, "child_0_0", &buffer));
    try T.expect(!has(try icons_in(ctx, "subagent_bar", &buffer), .hammer));
}

// no reference test: the reference has no dock (git grep -n -i dock_open a0301b53d -- src/gui);
//   a dock Subagent panel with no active tab shows the first open tab, timeline included.
test "subagent tab rules: the dock Subagent panel with no active tab draws the timeline" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    try app.set_current("root");
    try T.expect(!app.load_subagents(&.{.{ .session = "w_run", .state = "running" }}));
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.activate_subagent_tab(null);
    try T.expectEqual(1, app.subagent_tab_count());
    app.dock_open(.subagent, app.dock.find(.views).leaf);
    _ = try t.settle(ctx, &app);
    var buffer: [subagent_tabs.EMPTY_TEXT_BYTES_MAX]u8 = undefined;
    const empty = app.subagent_empty_text(&buffer);
    try T.expect(empty.len > 0);
    try T.expect(std.mem.find(u8, t.recorded(), empty) != null);
}

// no reference test: the reference has no dock (git grep -n -i dock_open a0301b53d -- src/gui);
//   with no open subagent tab, which is the normal state now, the panel says so.
test "subagent tab rules: the dock Subagent panel with no open tab shows no subagent" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    try app.set_current("root");
    try T.expect(!app.load_subagents(&.{.{ .session = "w_run", .state = "running" }}));
    try T.expectEqual(0, app.subagent_tab_count());
    app.dock_open(.subagent, app.dock.find(.views).leaf);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "No subagent open") != null);
}

/// Reads a subagent's transcript as `link.load_subagent` does: its timeline loads, its view resets.
fn load_transcript(app: *App, scratch: std.mem.Allocator, id: []const u8, items: []const u8) !void {
    const json = try std.mem.concat(scratch, u8, &.{
        "{\"snapshot_seq\":1,\"session\":{\"id\":\"",
        id,
        "\",\"status\":\"idle\",\"last_seq\":1},\"items\":[",
        items,
        "]}",
    });
    const snapshot = try std.json.parseFromSliceLeaky(client.wire.Snapshot, scratch, json, .{
        .ignore_unknown_fields = true,
    });
    try app.subagent_timeline.load(scratch, snapshot);
    app.subagent_view.reset();
    app.set_subagent_load(id, .ready);
}

/// Streams `count` lines into the output of tool row `item` of subagent `id`, from `offset`.
fn stream_output(
    app: *App,
    scratch: std.mem.Allocator,
    id: []const u8,
    seq: *i64,
    offset: *usize,
    prefix: []const u8,
) !void {
    for (0..3) |_| {
        seq.* += 1;
        const line = try std.fmt.allocPrint(scratch, "{s}-out-{d}\\n", .{ prefix, seq.* });
        const json = try std.fmt.allocPrint(scratch, "{{\"session\":\"{s}\",\"seq\":{d}," ++
            "\"type\":\"item.delta\",\"data\":{{\"item\":\"t1\",\"field\":\"output\"," ++
            "\"offset\":{d},\"text\":\"{s}\"}}}}", .{ id, seq.*, offset.*, line });
        const event = try std.json.parseFromSliceLeaky(client.wire.Event, scratch, json, .{
            .ignore_unknown_fields = true,
        });
        try T.expectEqual(.applied, try link.apply(app, scratch, .{ .event = event }));
        offset.* += line.len - 1;
    }
}

/// The text runs drawn inside the timeline, in draw order.
fn timeline_texts(ctx: *titan.Context, out: [][]const u8, boxes: []titan.metrics.Rect) !usize {
    const id = ctx.find_tag("timeline") orelse return error.TagNotFound;
    const list = ctx.box_of(id) orelse return error.TagNotFound;
    var count: usize = 0;
    for (ctx.commands.items) |c| {
        const text = switch (c.kind) {
            .text => |text| text,
            else => continue,
        };
        if (c.data != .none and ctx.data.items[@backingInt(c.data)].icon != .none) continue;
        if (!list.contains(c.box.center())) continue;
        if (count == out.len) return error.TooManyTexts;
        out[count] = ctx.event_text(text.text);
        boxes[count] = c.box;
        count += 1;
    }
    return count;
}

/// Each expected string is one drawn run, no run names the other subagent, and no two runs
/// overlap.
fn expect_subagent_frame(
    ctx: *titan.Context,
    expected: []const []const u8,
    other: []const u8,
) !void {
    var texts: [256][]const u8 = undefined;
    var boxes: [256]titan.metrics.Rect = undefined;
    const count = try timeline_texts(ctx, &texts, &boxes);
    for (expected) |want| {
        for (texts[0..count]) |got| {
            if (std.mem.eql(u8, want, got)) break;
        } else {
            std.debug.print("missing run \"{s}\"; drawn:\n", .{want});
            for (texts[0..count], boxes[0..count]) |got, box| {
                std.debug.print("  {d},{d} {d}x{d} \"{s}\"\n", .{
                    box.x, box.y, box.width, box.height, got,
                });
            }
            return error.MissingRun;
        }
    }
    for (texts[0..count]) |got| try T.expect(std.mem.find(u8, got, other) == null);
    for (boxes[0..count], 0..) |a, i| {
        for (boxes[i + 1 .. count], texts[i + 1 .. count]) |b, text| {
            const apart = a.x + a.width <= b.x + 0.5 or b.x + b.width <= a.x + 0.5 or
                a.y + a.height <= b.y + 0.5 or b.y + b.height <= a.y + 0.5;
            if (!apart) std.debug.print("\"{s}\" overlaps \"{s}\"\n", .{ texts[i], text });
            try T.expect(apart);
        }
    }
}

/// Clicks the drawn run that starts with `label`.
fn click_run(t: *Testing, ctx: *titan.Context, label: []const u8) !void {
    for (ctx.commands.items) |c| {
        const text = switch (c.kind) {
            .text => |text| text,
            else => continue,
        };
        if (!std.mem.startsWith(u8, ctx.event_text(text.text), label)) continue;
        return t.click(c.box.center());
    }
    return error.RunNotFound;
}

fn tab_of(app: *const App, id: []const u8) !u32 {
    for (0..app.subagent_tab_count()) |tab| {
        if (std.mem.eql(u8, app.subagent_tab_id(@intCast(tab)), id)) return @intCast(tab);
    }
    return error.TabNotFound;
}

// no reference test: the user's screenshot of 2026-12-04 (release-10e37820) shows the rows of
// one subagent drawn with the text of another after a tab switch.
test "subagent tab: switching tabs while output grows draws each subagent's own rows" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_current("root");
    try T.expect(!app.load_subagents(&.{
        .{ .session = "w_a", .state = "running" },
        .{ .session = "w_b", .state = "running" },
    }));
    const alpha = [_][]const u8{
        "Alpha task: list every file of the project tree",
        "Alpha answer: the files of the project tree are listed below.",
    };
    const beta = [_][]const u8{ "Beta ask", "Beta reply." };
    const items_a =
        \\{"id":"u1","kind":"user_message","status":"completed",
        \\"data":{"text":"Alpha task: list every file of the project tree"}},
        \\{"id":"t1","kind":"tool_call","status":"running",
        \\"data":{"tool":"bash","args":{"command":"ls -R"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed",
        \\"data":{"text":"Alpha answer: the files of the project tree are listed below."}}
    ;
    const items_b =
        \\{"id":"u1","kind":"user_message","status":"completed",
        \\"data":{"text":"Beta ask"}},
        \\{"id":"t1","kind":"tool_call","status":"running",
        \\"data":{"tool":"bash","args":{"command":"ls"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Beta reply."}}
    ;
    var seq_a: i64 = 1;
    var seq_b: i64 = 1;
    var out_a: usize = 0;
    var out_b: usize = 0;
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    try load_transcript(&app, scratch, "w_a", items_a);
    _ = try t.settle(ctx, &app);
    try stream_output(&app, scratch, "w_a", &seq_a, &out_a, "alpha");
    _ = try t.settle(ctx, &app);
    try expect_subagent_frame(ctx, &alpha, "Beta");
    try click_run(&t, ctx, "Show Work");
    _ = try t.settle(ctx, &app);
    try expect_subagent_frame(ctx, &alpha, "Beta");
    // The second subagent: its tab opens, its own transcript loads and its output grows.
    app.open_subagent(1);
    app.toggle_subagent_tab_pin(try tab_of(&app, "w_b"));
    try load_transcript(&app, scratch, "w_b", items_b);
    _ = try t.settle(ctx, &app);
    try stream_output(&app, scratch, "w_b", &seq_b, &out_b, "beta");
    _ = try t.settle(ctx, &app);
    try expect_subagent_frame(ctx, &beta, "Alpha");
    // Back to the first subagent: its kept timeline returns and draws its own rows.
    app.activate_subagent_tab(try tab_of(&app, "w_a"));
    try T.expect(app.subagent_load.state == .ready);
    _ = try t.settle(ctx, &app);
    try expect_subagent_frame(ctx, &alpha, "Beta");
    try stream_output(&app, scratch, "w_a", &seq_a, &out_a, "alpha");
    _ = try t.settle(ctx, &app);
    try expect_subagent_frame(ctx, &alpha, "Beta");
    // Main, then the second subagent again from its kept timeline.
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    app.activate_subagent_tab(try tab_of(&app, "w_b"));
    try T.expect(app.subagent_load.state == .ready);
    _ = try t.settle(ctx, &app);
    try expect_subagent_frame(ctx, &beta, "Alpha");
}

test "subagent tab: double-click selects a word and Cmd+C copies it" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_current("root");
    try T.expect(!app.load_subagents(&.{.{ .session = "w_a", .state = "running" }}));
    app.open_subagent(0);
    try load_transcript(&app, scratch, "w_a",
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Count"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Counting now"}}
    );
    _ = try t.settle(ctx, &app);
    var hit_pos: ?titan.metrics.Point = null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, ctx.event_text(cmd.kind.text.text), "Counting now")) {
            hit_pos = .{ .x = cmd.box.x + 12, .y = cmd.box.center().y };
            break;
        }
    }
    const pos = hit_pos orelse return error.MissingSubagentReply;
    try t.script.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .clicks = 2,
        .position = pos,
    } });
    try t.script.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .clicks = 2,
        .position = pos,
    } });
    _ = try t.settle(ctx, &app);
    try t.script.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try t.settle(ctx, &app);
    try T.expectEqualStrings("Counting", t.clipboard_text());
}

test "subagent tab rules: dock Subagent panel shows loading spinner or EmptyState with action" {
    const widths = [_]f32{ 1120, 1480 };
    for (widths) |w| {
        var app: App = .init(gpa);
        defer app.deinit();
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = w, .height = 720 }, 1));
        defer t.deinit();
        try app.set_current("root");
        app.dock_open(.subagent, app.dock.find(.views).leaf);

        // Loading state: spinner shown, no empty text.
        app.subagents.loading = true;
        _ = try t.settle(ctx, &app);
        try T.expect(ctx.find_tag("subagent_panel_loading") != null);
        try T.expect(ctx.find_tag("subagent_panel_loading_spinner") != null);
        try T.expect(ctx.find_tag("subagent_panel_empty") == null);
        try T.expect(std.mem.find(u8, t.recorded(), "Loading subagents…") != null);
        try T.expect(std.mem.find(u8, t.recorded(), "No subagent open") == null);

        // Empty with no subagents in roster: EmptyState without Open button.
        try T.expect(!app.load_subagents(&.{}));
        _ = try t.settle(ctx, &app);
        try T.expect(ctx.find_tag("subagent_panel_empty") != null);
        try T.expect(ctx.find_tag("subagent_panel_open") == null);
        try T.expect(std.mem.find(u8, t.recorded(), "No subagent open") != null);

        // Empty with a subagent in roster: Open subagent action opens it.
        try T.expect(!app.load_subagents(&.{.{ .session = "w_done", .state = "done" }}));
        _ = try t.settle(ctx, &app);
        const empty_box = ctx.box_of(ctx.find_tag("subagent_panel_empty").?).?;
        const open_box = ctx.box_of(ctx.find_tag("subagent_panel_open").?).?;
        try T.expect(open_box.y >= empty_box.y);
        try t.click_tag(ctx, "subagent_panel_open");
        _ = try t.settle(ctx, &app);
        try T.expectEqual(1, app.subagent_tab_count());
    }
}

test "subagent tab: step activity shows in sidebar and tabs and launcher drops Nets" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1600, .height = 900 }, 1));
    defer t.deinit();
    app.panels.sidebar_w = 620;
    try app.set_sessions(&.{
        .{ .id = "step_root", .title = "Check subagent step activity", .status = .idle },
    });
    try app.set_current("step_root");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const main_snap = try std.json.parseFromSliceLeaky(
        client.wire.Snapshot,
        arena.allocator(),
        "{\"session\":{\"id\":\"step_root\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"snapshot_seq\":1," ++
            "\"items\":[{\"id\":\"m1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Check subagent step activity\"}}]}",
        .{},
    );
    try app.load_current(arena.allocator(), "step_root", &main_snap, .existing);
    try update_from_json(
        &app,
        "{\"session\":\"w_tool\",\"name\":\"subagent: Build lane\",\"state\":\"running\"," ++
            "\"role\":\"subagent\",\"activity\":\"tool\",\"plan\":4,\"step\":2," ++
            "\"plan_summary\":{\"id\":4,\"title\":\"Build\"," ++
            "\"step_title\":\"Build the server\"," ++
            "\"step_state\":\"active\",\"steps_total\":3,\"steps_done\":1}," ++
            "\"running_tool\":{\"call\":\"zig build\",\"since_ms\":1000}}",
    );
    try update_from_json(
        &app,
        "{\"session\":\"w_blocked\",\"name\":\"subagent: Blocked lane\",\"state\":\"done\"," ++
            "\"role\":\"subagent\",\"reason\":\"reported_blocked\"," ++
            "\"result\":\"disk below 13 GiB\",\"plan\":4,\"step\":3," ++
            "\"plan_summary\":{\"id\":4,\"title\":\"Build\",\"step_title\":\"Verify gate\"," ++
            "\"step_state\":\"blocked\",\"steps_total\":3,\"steps_done\":2}}",
    );
    app.wall_ms = 1000;
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "child_0_0", "0s · zig build"));
    try T.expect(try drawn_in(ctx, "child_0_0", "Step 2: Build the server"));
    try T.expect(try drawn_in(ctx, "child_0_1", "Blocked · disk below 13 GiB"));
    try T.expect(try drawn_in(ctx, "child_0_1", "Step 3: Verify gate"));

    // Restore narrow sidebar width before opening subagent tabs (as the script's drag back).
    app.panels.sidebar_w = 256;
    _ = try t.settle(ctx, &app);
    // Open running subagent tab and verify transcript, bar, and full detail line.
    try t.click_tag(ctx, "child_0_0");
    _ = try t.settle(ctx, &app);
    try load_transcript(
        &app,
        arena.allocator(),
        "w_tool",
        "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Running zig build now.\"}}",
    );
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Running zig build now.") != null);
    try T.expect(try drawn_in(ctx, "subagent_bar", "0s · zig build"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Step 2: Build the server"));
    try T.expect(std.mem.find(u8, t.recorded(), "Net ") == null);

    // Open blocked subagent tab and verify transcript, bar, and full detail line.
    try t.click_tag(ctx, "child_0_1");
    _ = try t.settle(ctx, &app);
    try load_transcript(
        &app,
        arena.allocator(),
        "w_blocked",
        "{\"id\":\"a2\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Blocked on disk space.\"}}",
    );
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Blocked on disk space.") != null);
    try T.expect(try drawn_in(ctx, "subagent_bar", "Blocked · disk below 13 GiB"));
    try T.expect(try drawn_in(ctx, "subagent_bar", "Step 3: Verify gate"));

    // Return to main via Back to main and verify + launcher has Files and not Nets.
    var back_box: ?titan.metrics.Rect = null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, ctx.event_text(cmd.kind.text.text), "Back to main")) {
            back_box = cmd.box;
            break;
        }
    }
    try t.click((back_box orelse return error.MissingBackButton).center());
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Check subagent step activity") != null);
    try t.click_tag(ctx, "center_plus");
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "\"Files\"") != null);
    try T.expect(std.mem.find(u8, t.recorded(), "\"Nets\"") == null);
}

test "subagent tab menu: Escape and a click outside close it" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{ .session = "w_a", .state = "running" });
    app.open_subagent(0);
    _ = try t.settle(ctx, &app);

    for ([_]bool{ false, true }) |outside| {
        const tab = try Testing.center_of(ctx, "subagent_tab_0");
        try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = tab } });
        _ = try t.settle(ctx, &app);
        try T.expect(ctx.find_tag("view_menu") != null);
        try T.expect(ctx.find_tag("subagent_pin") != null);

        if (outside) {
            const card = ctx.box_of(ctx.find_tag("view_menu").?).?;
            try t.click(.{ .x = card.x + card.width + 60, .y = card.y + card.height + 60 });
        } else {
            try t.press_key(.escape, .{});
        }
        _ = try t.settle(ctx, &app);
        try T.expect(ctx.find_tag("view_menu") == null);
        try T.expectEqual(.closed, app.diff.launcher);
    }
}

test "subagent tab: wire effort shows next to model in status bar and sidebar card" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_subagent(.{
        .session = "w_a",
        .state = "running",
        .name = "parser",
        .model = "anthropic/claude-opus-5-5",
        .effort = .medium,
    });
    app.open_subagent(0);
    _ = try t.settle(ctx, &app);

    try T.expectEqualStrings("medium", app.subagents.meta[0].thinking.get());
    try T.expect(std.mem.find(u8, t.recorded(), "claude-opus-5-5 · medium") != null);

    // Background subagent also keeps model and effort for its sidebar hover card.
    const bg_rows = [_]client.wire.SubagentInfo{.{
        .session = "w_bg",
        .state = "running",
        .name = "reviewer",
        .model = "openai-chatgpt/gpt-6.2-astra",
        .effort = .high,
    }};
    try app.side.background.append("other_root", &bg_rows, &.{});
    const bg_meta = &app.side.background.meta[0];
    try T.expectEqualStrings("openai-chatgpt/gpt-6.2-astra", bg_meta.model.get());
    try T.expectEqualStrings("high", bg_meta.thinking.get());
}

test "subagent tab: workflow line shows in sidebar and subagent bar and drops empty parts" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");

    try update_from_json(
        &app,
        "{\"session\":\"w_wf\",\"name\":\"workflow: deploy\",\"state\":\"running\"," ++
            "\"agent\":\"workflow\",\"role\":\"workflow\"," ++
            "\"workflow\":{\"name\":\"deploy\",\"step\":4,\"verb\":\"check\"," ++
            "\"state\":\"failed\",\"reason\":\"the check failed\"}}",
    );
    app.open_subagent(0);
    _ = try t.settle(ctx, &app);
    const full_line = "Workflow deploy step 4 check · failed: the check failed";
    try T.expect(try drawn_in(ctx, "subagent_bar", full_line));
    try T.expect(try drawn_prefix_in(ctx, "child_0_0", "Workflow deploy"));

    // Empty reason drops ": REASON".
    try update_from_json(
        &app,
        "{\"session\":\"w_wf\",\"name\":\"workflow: deploy\",\"state\":\"running\"," ++
            "\"agent\":\"workflow\",\"role\":\"workflow\"," ++
            "\"workflow\":{\"name\":\"deploy\",\"step\":2,\"verb\":\"code\"," ++
            "\"state\":\"running\"}}",
    );
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "subagent_bar", "Workflow deploy step 2 code · running"));

    // Empty state and reason drops " · STATE: REASON".
    try update_from_json(
        &app,
        "{\"session\":\"w_wf\",\"name\":\"workflow: deploy\",\"state\":\"queued\"," ++
            "\"agent\":\"workflow\",\"role\":\"workflow\"," ++
            "\"workflow\":{\"name\":\"deploy\",\"step\":1,\"verb\":\"code\"}}",
    );
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "subagent_bar", "Workflow deploy step 1 code"));
}

fn make_chat_items(
    alloc: std.mem.Allocator,
    from_idx: u32,
    count: u32,
) ![]client.wire.Item {
    const items = try alloc.alloc(client.wire.Item, count);
    for (items, 0..) |*it, k| {
        const n = from_idx + @as(u32, @intCast(k));
        const id = try std.fmt.allocPrint(alloc, "m_{d}", .{n});
        const text = try std.fmt.allocPrint(
            alloc,
            "Main message {d} with enough text to wrap onto multiple lines in the chat.",
            .{n},
        );
        it.* = .{
            .id = id,
            .kind = if (n % 2 == 0) .user_message else .agent_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                std.json.Value,
                alloc,
                try std.fmt.allocPrint(alloc, "{{\"text\":\"{s}\"}}", .{text}),
                .{},
            ),
        };
    }
    return items;
}

fn make_turn_script_items(
    alloc: std.mem.Allocator,
    from_turn: u32,
    to_turn: u32,
) ![]client.wire.Item {
    const turns = to_turn - from_turn + 1;
    const items = try alloc.alloc(client.wire.Item, turns * 3);
    var out_lines: std.ArrayList(u8) = .empty;
    for (1..25) |n| {
        if (n > 1) try out_lines.append(alloc, '\n');
        try out_lines.print(alloc, "output line {d:0>2}", .{n});
    }
    for (0..turns) |k| {
        const turn_num = from_turn + @as(u32, @intCast(k));
        const base = k * 3;
        items[base] = .{
            .id = try std.fmt.allocPrint(alloc, "u_{d}", .{turn_num}),
            .kind = .user_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                std.json.Value,
                alloc,
                try std.fmt.allocPrint(alloc, "{{\"text\":\"Turn {d} prompt\"}}", .{turn_num}),
                .{},
            ),
        };
        items[base + 1] = .{
            .id = try std.fmt.allocPrint(alloc, "s_{d}", .{turn_num}),
            .kind = .tool_call,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                std.json.Value,
                alloc,
                try std.fmt.allocPrint(
                    alloc,
                    "{{\"tool\":\"codemode\",\"args\":{{\"code\":\"text({d})\"}}," ++
                        "\"output\":{f},\"x-ymir/call_id\":\"c_{d}\"}}",
                    .{ turn_num, std.json.fmt(out_lines.items, .{}), turn_num },
                ),
                .{},
            ),
        };
        items[base + 2] = .{
            .id = try std.fmt.allocPrint(alloc, "a_{d}", .{turn_num}),
            .kind = .agent_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                std.json.Value,
                alloc,
                try std.fmt.allocPrint(alloc, "{{\"text\":\"Turn {d} reply\"}}", .{turn_num}),
                .{},
            ),
        };
    }
    return items;
}

test "session panel keep: main stays at tail after subagent or session switch" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const subagent_items = [_]client.wire.Item{.{
        .id = "w_m0",
        .kind = .agent_message,
        .status = .completed,
        .data = try std.json.parseFromSliceLeaky(
            std.json.Value,
            alloc,
            "{\"text\":\"Short subagent output.\"}",
            .{},
        ),
    }};
    const other_items = [_]client.wire.Item{.{
        .id = "o_m0",
        .kind = .agent_message,
        .status = .completed,
        .data = try std.json.parseFromSliceLeaky(
            std.json.Value,
            alloc,
            "{\"text\":\"Other session message.\"}",
            .{},
        ),
    }};

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{
        .{ .id = "root", .status = .idle },
        .{ .id = "other", .status = .idle },
    });
    try app.set_current("root");
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "root", .status = .idle, .last_seq = 1 },
        .items = try make_chat_items(alloc, 0, 60),
    });
    try app.update_subagent(.{ .session = "w_1", .state = "done", .name = "sub" });

    // Main starts at the tail; clicking a message at the bottom sets cursor_pointed while at tail.
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.has_vbar);
    try T.expect(!app.view.away);
    try T.expect(app.view.scroll_anchor.follow_tail);
    const old_bottom = app.view.last_first;
    app.view.cursor = 58;
    app.view.cursor_pointed = true;
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.scroll_anchor.follow_tail);

    // Switch to subagent tab; while away, 15 new items arrive on main.
    app.open_subagent(0);
    try app.subagent_timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "w_1", .status = .idle, .last_seq = 1 },
        .items = &subagent_items,
    });
    app.set_subagent_load("w_1", .ready);
    _ = try t.settle(ctx, &app);

    try app.timeline.load(alloc, .{
        .snapshot_seq = 2,
        .session = .{ .id = "root", .status = .idle, .last_seq = 2 },
        .items = try make_chat_items(alloc, 0, 75),
    });

    // Return to main: must advance to the new tail, never jump up to old_bottom.
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try T.expect(!app.view.away);
    try T.expect(app.view.scroll_anchor.follow_tail);
    try T.expect(app.view.last_first > old_bottom);
    try T.expect(std.mem.find(u8, t.recorded(), "Main message 74") != null);

    // Switch to another session, then return to main with a shifted `.auto` tail reload.
    try app.switch_session("other", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "other", .status = .idle, .last_seq = 1 },
        .items = &other_items,
    });
    _ = try t.settle(ctx, &app);

    try app.switch_session("root", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 3,
        .session = .{ .id = "root", .status = .idle, .last_seq = 3 },
        .items = try make_chat_items(alloc, 15, 75),
    });
    _ = try t.settle(ctx, &app);
    try T.expect(!app.view.away);
    try T.expect(app.view.scroll_anchor.follow_tail);
    try T.expect(std.mem.find(u8, t.recorded(), "Main message 89") != null);
}

test "session panel keep: returning stays at the end and marks the new rows" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const other_items = [_]client.wire.Item{.{
        .id = "o_m0",
        .kind = .agent_message,
        .status = .completed,
        .data = try std.json.parseFromSliceLeaky(
            std.json.Value,
            alloc,
            "{\"text\":\"Other session message.\"}",
            .{},
        ),
    }};

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{
        .{ .id = "alpha", .status = .idle },
        .{ .id = "beta", .status = .idle },
    });
    try app.set_current("alpha");
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "alpha", .status = .idle, .last_seq = 1 },
        .items = try make_chat_items(alloc, 0, 5),
    });
    _ = try t.settle(ctx, &app);
    try T.expect(!app.view.away);
    try T.expect(app.view.scroll_anchor.follow_tail);

    // Leave alpha for beta while alpha receives a long background turn.
    try app.switch_session("beta", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "beta", .status = .idle, .last_seq = 1 },
        .items = &other_items,
    });
    _ = try t.settle(ctx, &app);

    // Return to alpha: the view stays at the end; the divider waits above the first new row.
    try app.switch_session("alpha", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 2,
        .session = .{ .id = "alpha", .status = .idle, .last_seq = 2 },
        .items = try make_chat_items(alloc, 0, 65),
    });
    _ = try t.settle(ctx, &app);
    try T.expectEqual(6, app.view.unseen_at);
    try T.expect(!app.view.away);
    try T.expect(std.mem.find(u8, t.recorded(), "Main message 64") != null);
    app.view.rail_go = 5;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "New since") != null);
}

test "session panel keep: mid-history scroll anchor survives tail shift" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const subagent_items = [_]client.wire.Item{.{
        .id = "w_m0",
        .kind = .agent_message,
        .status = .completed,
        .data = try std.json.parseFromSliceLeaky(
            std.json.Value,
            alloc,
            "{\"text\":\"Short subagent output.\"}",
            .{},
        ),
    }};
    const other_items = [_]client.wire.Item{.{
        .id = "o_m0",
        .kind = .agent_message,
        .status = .completed,
        .data = try std.json.parseFromSliceLeaky(
            std.json.Value,
            alloc,
            "{\"text\":\"Other session message.\"}",
            .{},
        ),
    }};

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{
        .{ .id = "root", .status = .idle },
        .{ .id = "other", .status = .idle },
    });
    try app.set_current("root");
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "root", .status = .idle, .last_seq = 1 },
        .items = try make_chat_items(alloc, 0, 60),
    });
    try app.update_subagent(.{ .session = "w_1", .state = "done", .name = "sub" });

    _ = try t.settle(ctx, &app);
    const bottom_first = app.view.last_first;
    // Scroll to mid-history so scroll_anchor captures a stable item_id + line_offset.
    app.view.away = true;
    app.view.last_first = bottom_first / 2;
    app.view.restore_top = true;
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.away);
    try T.expect(!app.view.scroll_anchor.follow_tail);
    const anchor_id = app.view.scroll_anchor.item_id;
    const anchor_offset = app.view.scroll_anchor.line_offset;
    const initial_row = app.view.line_at(app.view.last_first).row;
    const anchored_item_id = try alloc.dupe(u8, app.timeline.row(initial_row).id);
    try T.expect(initial_row >= 15);

    // Switch to subagent; while away, `.auto` tail drops 10 oldest items and adds 10 new items.
    app.open_subagent(0);
    try app.subagent_timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "w_1", .status = .idle, .last_seq = 1 },
        .items = &subagent_items,
    });
    app.set_subagent_load("w_1", .ready);
    _ = try t.settle(ctx, &app);

    try app.timeline.load(alloc, .{
        .snapshot_seq = 2,
        .session = .{ .id = "root", .status = .idle, .last_seq = 2 },
        .items = try make_chat_items(alloc, 10, 60),
    });
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.away);
    try T.expect(!app.view.scroll_anchor.follow_tail);
    try T.expectEqual(anchor_id, app.view.scroll_anchor.item_id);
    try T.expectEqual(anchor_offset, app.view.scroll_anchor.line_offset);
    const after_subagent_row = app.view.line_at(app.view.last_first).row;
    try T.expectEqualStrings(anchored_item_id, app.timeline.row(after_subagent_row).id);
    try T.expectEqual(initial_row - 10, after_subagent_row);

    // Switch to another session and return after another `.auto` shift of 5 items.
    try app.switch_session("other", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "other", .status = .idle, .last_seq = 1 },
        .items = &other_items,
    });
    _ = try t.settle(ctx, &app);

    try app.switch_session("root", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 3,
        .session = .{ .id = "root", .status = .idle, .last_seq = 3 },
        .items = try make_chat_items(alloc, 15, 60),
    });
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.away);
    try T.expect(!app.view.scroll_anchor.follow_tail);
    const after_session_row = app.view.line_at(app.view.last_first).row;
    try T.expectEqualStrings(anchored_item_id, app.timeline.row(after_session_row).id);
    try T.expectEqual(initial_row - 15, after_session_row);
}

test "session panel keep: script and fold survive >64 switches via LRU and root pin" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    // Load turns 1..3: turn2 is u_2 (row 3), s_2 (row 4), a_2 (row 5).
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "root", .status = .idle, .last_seq = 1 },
        .items = try make_turn_script_items(alloc, 1, 3),
    });
    _ = try t.settle(ctx, &app);

    // Open turn 2 fold and expand script s_2 + Show all (output_full).
    try T.expect(app.view.folds.items[5].head);
    app.view.toggle_turn_fold(5);
    _ = try t.settle(ctx, &app);
    try T.expect(!app.view.folds.items[4].hidden);
    app.view.set_open(4, true);
    app.view.output_full.set(4);
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.open.isSet(4));
    try T.expect(app.view.output_full.isSet(4));

    // Part 1: Open >64 distinct subagents without returning to root.
    // Active root protection must prevent root's keep from being evicted.
    var batch1: [40]client.wire.SubagentInfo = undefined;
    for (&batch1, 0..) |*row, i| {
        row.* = .{
            .session = try std.fmt.allocPrint(alloc, "w_{d}", .{i}),
            .state = "done",
            .name = "sub",
        };
    }
    _ = app.load_subagents(&batch1);
    for (0..batch1.len) |i| {
        app.open_subagent(@intCast(i));
    }
    // Refresh roster with a second batch (keeping active w_39 so root stays inactive).
    var batch2: [40]client.wire.SubagentInfo = undefined;
    batch2[0] = batch1[batch1.len - 1];
    for (batch2[1..], 0..) |*row, i| {
        row.* = .{
            .session = try std.fmt.allocPrint(alloc, "w_{d}", .{batch1.len + i}),
            .state = "done",
            .name = "sub",
        };
    }
    _ = app.load_subagents(&batch2);
    for (1..batch2.len) |i| {
        app.open_subagent(@intCast(i));
    }
    try T.expectEqual(@as(usize, App.SESSION_PANEL_KEEPS_MAX), app.session_panel_keeps.items.len);

    // Return to root with a shifted `.auto` reload (turns 2..4 -> s_2 shifts from row 4 to row 1).
    try app.timeline.load(alloc, .{
        .snapshot_seq = 2,
        .session = .{ .id = "root", .status = .idle, .last_seq = 2 },
        .items = try make_turn_script_items(alloc, 2, 4),
    });
    app.activate_subagent_tab(null);
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.turn_folds_open.isSet(1));
    try T.expect(!app.view.folds.items[1].hidden);
    try T.expect(app.view.open.isSet(1));
    try T.expect(app.view.output_full.isSet(1));
    try T.expect(!app.view.open.isSet(4));

    // Part 2: LRU promotion across >64 session switches keeps root and evicts cold keeps.
    try app.switch_session("cold_session", .existing);
    app.view.away = true;
    app.view.last_first = 12;

    var s_idx: u32 = 0;
    while (s_idx < App.SESSION_PANEL_KEEPS_MAX + 10) : (s_idx += 1) {
        if (s_idx % 20 == 0) {
            // Revisit root so LRU promotes root to MRU while cold_session stays LRU.
            try app.switch_session("root", .existing);
        }
        const sid = try std.fmt.allocPrint(alloc, "sess_{d}", .{s_idx});
        try app.switch_session(sid, .existing);
    }
    try T.expectEqual(@as(usize, App.SESSION_PANEL_KEEPS_MAX), app.session_panel_keeps.items.len);

    // Cold session was evicted (resets to default); root's script and turn fold survived.
    try app.switch_session("cold_session", .existing);
    try T.expect(!app.view.away);
    try T.expectEqual(@as(u32, 0), app.view.last_first);

    try app.switch_session("root", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 3,
        .session = .{ .id = "root", .status = .idle, .last_seq = 3 },
        .items = try make_turn_script_items(alloc, 2, 5),
    });
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.turn_folds_open.isSet(1));
    try T.expect(!app.view.folds.items[1].hidden);
    try T.expect(app.view.open.isSet(1));
    try T.expect(app.view.output_full.isSet(1));
}

test "center tab strip: overflow wheel scroll, reverse setting, chevrons, and active tab reveal" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    var subs: [7]client.wire.SubagentInfo = undefined;
    for (&subs, 0..) |*sub, idx| {
        sub.* = .{
            .session = try std.fmt.allocPrint(alloc, "del_{d}", .{idx + 1}),
            .state = "running",
            .name = try std.fmt.allocPrint(alloc, "Task number {d} for the strip", .{idx + 1}),
            .agent = "reviewer",
            .role = "reviewer",
        };
    }
    _ = app.load_subagents(&subs);
    for (0..subs.len) |idx| {
        app.open_subagent(@intCast(idx));
        app.toggle_subagent_tab_pin(@intCast(idx));
    }
    app.activate_subagent_tab(null);
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 820, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // Strip overflows: right chevron is drawn, left chevron is not at offset 0.
    try T.expect(ctx.find_tag("tabs_scroll_right") != null);
    try T.expect(ctx.find_tag("tabs_scroll_left") == null);
    try T.expectEqual(@as(f32, 0), app.diff.center_tabs_scroll.offset);

    // Vertical wheel over the strip scrolls right (positive offset) and reveals left chevron.
    const strip_box = ctx.box_of(ctx.find_tag("center_tabs").?).?;
    const mid: titan.metrics.Point = .{
        .x = strip_box.x + strip_box.width / 2,
        .y = strip_box.y + strip_box.height / 2,
    };
    try t.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = 0, .y = -600 } } });
    _ = try t.settle(ctx, &app);
    try T.expect(app.diff.center_tabs_scroll.offset > 0);
    try T.expect(ctx.find_tag("tabs_scroll_left") != null);

    // Horizontal wheel left scrolls back toward 0.
    const scrolled = app.diff.center_tabs_scroll.offset;
    try t.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = -600, .y = 0 } } });
    _ = try t.settle(ctx, &app);
    try T.expect(app.diff.center_tabs_scroll.offset < scrolled);

    // Reverse tab scrolling flips horizontal/vertical wheel direction.
    app.client_settings.tabs_wheel_reverse = true;
    try t.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = -600, .y = 0 } } });
    _ = try t.settle(ctx, &app);
    try T.expect(app.diff.center_tabs_scroll.offset > 0);

    // Clicking left chevron steps back; activating last hidden tab reveals it whole.
    app.diff.center_tabs_scroll.offset = 0;
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "tabs_scroll_right");
    _ = try t.settle(ctx, &app);
    try T.expect(app.diff.center_tabs_scroll.offset > 0);

    app.diff.center_tabs_scroll.offset = 0;
    _ = try t.settle(ctx, &app);
    app.activate_subagent_tab(6);
    _ = try t.settle(ctx, &app);
    try T.expect(app.diff.center_tabs_scroll.offset > 0);
}

test "session panel keep: files view scroll, active line, and find query round-trip" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_file_a");
    try T.expect(app.files.open(.{ .path = "src/main.zig" }));
    app.diff.file_shown = true;
    app.files.body.first = 420;
    app.files.scroll_x = 128.5;
    app.files.active_line = 425;
    app.files.find.shown = true;
    const query = "needle";
    @memcpy(app.files.find.query[0..query.len], query);
    app.files.find.len = query.len;

    try app.switch_session("s_file_b", .existing);
    try T.expectEqual(@as(?[]const u8, null), app.files.open_path());
    try T.expectEqual(@as(u32, 0), app.files.body.first);
    try T.expectEqual(@as(f32, 0), app.files.scroll_x);
    try T.expectEqual(@as(?u32, null), app.files.active_line);
    try T.expect(!app.files.find.shown);

    try app.switch_session("s_file_a", .existing);
    try T.expectEqualStrings("src/main.zig", app.files.open_path() orelse "");
    try T.expect(app.diff.file_shown);
    try T.expectEqual(@as(u32, 420), app.files.body.first);
    try T.expectEqual(@as(f32, 128.5), app.files.scroll_x);
    try T.expectEqual(@as(?u32, 425), app.files.active_line);
    try T.expect(app.files.find.shown);
    try T.expectEqualStrings(query, app.files.find.query[0..app.files.find.len]);
}

test "main_strip: leaving an unpinned subagent tab via Main, /btw, or launcher does not crash" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    try app.update_subagent(.{ .session = "w_pin", .state = "running" });
    try app.update_subagent(.{ .session = "w_tmp", .state = "done" });

    // 1. Clicking Main from an unpinned subagent tab closes the tab after the strip loop.
    app.open_subagent(1);
    try T.expectEqual(@as(u32, 1), app.subagent_tab_count());
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "main_tab");
    _ = try t.settle(ctx, &app);
    try T.expectEqual(@as(?u32, null), app.active_subagent_tab());
    try T.expectEqual(@as(u32, 0), app.subagent_tab_count());

    // 2. Clicking /btw from an unpinned subagent tab closes the tab after the strip loop.
    try app.btw.set("root", "b_side");
    app.open_subagent(1);
    try T.expectEqual(@as(u32, 1), app.subagent_tab_count());
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "btw_tab");
    _ = try t.settle(ctx, &app);
    try T.expectEqual(@as(?u32, null), app.active_subagent_tab());
    try T.expectEqual(@as(u32, 0), app.subagent_tab_count());

    // 3. Picking an already-open pinned subagent in the sidebar while an unpinned tab is
    // active closes the unpinned tab after the strip loop.
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.open_subagent(1);
    try T.expectEqual(@as(u32, 2), app.subagent_tab_count());
    try T.expectEqual(@as(?u32, 1), app.active_subagent_tab());
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "child_0_0");
    _ = try t.settle(ctx, &app);
    try T.expectEqual(@as(u32, 1), app.subagent_tab_count());
    try T.expectEqual(@as(?u32, 0), app.active_subagent_tab());
    try T.expectEqualStrings("w_pin", app.subagent_tab_id(0));
}

test "view launcher: + menu contains zero subagent entries when subagents exist" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    try app.update_subagent(.{ .session = "w_alpha", .name = "Alpha worker", .state = "running" });
    try app.update_subagent(.{ .session = "w_beta", .name = "Beta worker", .state = "done" });
    try T.expectEqual(@as(u32, 2), app.subagent_count());
    _ = try t.settle(ctx, &app);

    for ([_][]const u8{ "center_plus", "surf_plus" }) |plus_tag| {
        try t.click_tag(ctx, plus_tag);
        _ = try t.settle(ctx, &app);
        const menu_id = ctx.find_tag("view_menu") orelse return error.MissingViewMenu;
        const menu_box = ctx.box_of(menu_id) orelse return error.MissingViewMenuBox;
        try T.expect(ctx.find_tag("view_diff") != null);
        try T.expect(ctx.find_tag("view_files") != null);
        try T.expect(ctx.find_tag("view_plan") != null);
        try T.expectEqual(@as(?titan.Id, null), ctx.find_tag("subagent_open_0"));
        try T.expectEqual(@as(?titan.Id, null), ctx.find_tag("subagent_open_1"));
        for (ctx.commands.items) |cmd| {
            if (cmd.kind != .text) continue;
            if (!menu_box.contains(cmd.box.center())) continue;
            const label = ctx.event_text(cmd.kind.text.text);
            try T.expect(std.mem.find(u8, label, "Alpha worker") == null);
            try T.expect(std.mem.find(u8, label, "Beta worker") == null);
        }
        try t.click_tag(ctx, plus_tag);
        _ = try t.settle(ctx, &app);
    }
}
test "session panel keep: leaving marks rows seen and same-session switch keeps main scroll" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const other_items = [_]client.wire.Item{.{
        .id = "o_m0",
        .kind = .agent_message,
        .status = .completed,
        .data = try std.json.parseFromSliceLeaky(
            std.json.Value,
            alloc,
            "{\"text\":\"Other session message.\"}",
            .{},
        ),
    }};

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{
        .{ .id = "alpha", .status = .idle },
        .{ .id = "beta", .status = .idle },
    });
    try app.set_current("alpha");
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "alpha", .status = .idle, .last_seq = 1 },
        .items = try make_chat_items(alloc, 0, 5),
    });
    _ = try t.settle(ctx, &app);

    // Leave alpha while it grows to 65 items, return (shows New since), then leave again.
    try app.switch_session("beta", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "beta", .status = .idle, .last_seq = 1 },
        .items = &other_items,
    });
    _ = try t.settle(ctx, &app);

    try app.switch_session("alpha", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 2,
        .session = .{ .id = "alpha", .status = .idle, .last_seq = 2 },
        .items = try make_chat_items(alloc, 0, 65),
    });
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.unseen_at != null);

    // Click Scroll to end, then leave and come back: must stay at tail, never jump back to row 5.
    app.view.follow_requested = true;
    app.view.unseen_at = null;
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.scroll_anchor.follow_tail);

    try app.switch_session("beta", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = "beta", .status = .idle, .last_seq = 1 },
        .items = &other_items,
    });
    _ = try t.settle(ctx, &app);

    try app.switch_session("alpha", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 2,
        .session = .{ .id = "alpha", .status = .idle, .last_seq = 2 },
        .items = try make_chat_items(alloc, 0, 65),
    });
    _ = try t.settle(ctx, &app);
    try T.expect(app.view.unseen_at == null);
    try T.expect(!app.view.away);
    try T.expect(app.view.scroll_anchor.follow_tail);
    try T.expect(std.mem.find(u8, t.recorded(), "Main message 64") != null);

    // Same-session switch while a subagent tab is active must restore main scroll choices cleanly.
    try app.update_subagent(.{ .session = "w_1", .state = "done", .name = "Worker" });
    app.open_subagent(0);
    _ = try t.settle(ctx, &app);
    try app.switch_session("alpha", .existing);
    try app.timeline.load(alloc, .{
        .snapshot_seq = 2,
        .session = .{ .id = "alpha", .status = .idle, .last_seq = 2 },
        .items = try make_chat_items(alloc, 0, 65),
    });
    _ = try t.settle(ctx, &app);
    try T.expectEqual(@as(?u32, null), app.active_subagent_tab());
    try T.expect(!app.view.away);
    try T.expect(app.view.scroll_anchor.follow_tail);
    try T.expect(std.mem.find(u8, t.recorded(), "Main message 64") != null);
}
/// Two sessions with long chats, drawn as in the window; a visit parks no timeline.
const ReturnFrame = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    app: App = .init(gpa),
    ctx: *titan.Context,
    t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1)),
    seq: i64 = 0,

    fn deinit(f: *ReturnFrame) void {
        f.t.deinit();
        f.ctx.destroy(gpa);
        f.app.deinit();
        f.arena.deinit();
    }

    fn show(f: *ReturnFrame, id: []const u8, items: []client.wire.Item, older: ?[]const u8) !void {
        f.seq += 1;
        try f.app.switch_session(id, .existing);
        try f.app.timeline.load(f.arena.allocator(), .{
            .snapshot_seq = f.seq,
            .session = .{ .id = id, .status = .idle, .last_seq = f.seq },
            .items = items,
            .history_cursor = older,
        });
    }

    fn show_main(f: *ReturnFrame, id: []const u8, from: u32, count: u32) !void {
        const items = try make_chat_items(f.arena.allocator(), from, count);
        return f.show(id, items, if (from > 0) "older" else null);
    }

    fn wheel(f: *ReturnFrame, rows: f32) !void {
        _ = try f.t.settle(f.ctx, &f.app);
        try f.t.push(.{ .wheel = .{
            .position = .{ .x = 600, .y = 200 },
            .delta = .{ .x = 0, .y = -rows },
        } });
        _ = try f.t.settle(f.ctx, &f.app);
        try T.expect(f.app.view.away);
    }

    fn frame(f: *ReturnFrame) !void {
        _ = try titan.renderer.run_frame(f.ctx, &f.t, &f.app);
    }

    /// The first message line that the last frame drew, with its place; "" for none.
    fn top(f: *ReturnFrame) ![]const u8 {
        var lines = std.mem.splitScalar(u8, f.t.recorded(), '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "Main message") == null) continue;
            return f.arena.allocator().dupe(u8, line);
        }
        return "";
    }

    /// Each of the next frames shows rows, with the first loaded row at the top.
    fn expect_first_row(f: *ReturnFrame) !void {
        for (0..3) |_| {
            try f.frame();
            try T.expect((try f.top()).len > 0);
            try T.expect(f.app.view.last_first < f.app.view.line_starts.items[1]);
        }
    }

    /// Each of the next frames draws `kept` at its place.
    fn expect_kept(f: *ReturnFrame, kept: []const u8, anchor: timeline_view.ScrollAnchor) !void {
        try T.expect(kept.len > 0);
        for (0..6) |_| {
            try f.frame();
            try T.expectEqualStrings(kept, try f.top());
        }
        try T.expectEqualDeep(anchor, f.app.view.scroll_anchor);
        try T.expect(f.app.view.away);
    }

    /// A frame without the kept row asks for the next older page.
    fn expect_older_asked(f: *ReturnFrame) !void {
        f.app.intent = .none;
        try f.frame();
        if (f.app.intent != .older_items) try f.frame();
        try T.expectEqual(.older_items, std.meta.activeTag(f.app.intent));
        f.app.intent = .none;
    }

    /// The open session now has `count` items; the last one is a new prompt.
    fn prompt_comes(f: *ReturnFrame, count: u32) !void {
        const items = try make_chat_items(f.arena.allocator(), 0, count);
        items[count - 1].kind = .user_message;
        f.seq += 1;
        try f.app.timeline.load(f.arena.allocator(), .{
            .snapshot_seq = f.seq,
            .session = .{ .id = "one", .status = .idle, .last_seq = f.seq },
            .items = items,
        });
    }

    /// The host lost events of the open session "one": its snapshot now starts at item `from`.
    fn resync(f: *ReturnFrame, from: u32, count: u32) !void {
        const arena = f.arena.allocator();
        f.seq += 1;
        const snapshot: client.wire.Snapshot = .{
            .snapshot_seq = f.seq,
            .session = .{ .id = "one", .title = "Chat", .status = .idle, .last_seq = f.seq },
            .items = try make_chat_items(arena, from, count),
            .history_cursor = "older",
        };
        try f.app.load_current(arena, "one", &snapshot, .existing);
    }

    /// The page of `count` items before item `from`, as the reply of `session/items` puts it.
    fn older_page(f: *ReturnFrame, from: u32, count: u32) !void {
        const items = try make_chat_items(f.arena.allocator(), from, count);
        f.app.intent = .none;
        const added = try f.app.timeline.prepend(f.arena.allocator(), .{
            .items = items,
            .next = if (from > 0) "older" else null,
        });
        try f.app.view.prepend_rows(gpa, added);
    }
};

test "session return: two chats keep their row, line and pixels over five switches" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    const ids = [_][]const u8{ "one", "two" };
    const firsts = [_]u32{ 0, 200 };
    var kept: [2][]const u8 = undefined;
    var anchors: [2]timeline_view.ScrollAnchor = undefined;
    for (ids, firsts, [_]f32{ 21.3, 8.6 }, 0..) |id, first, rows, i| {
        try f.show_main(id, first, 90);
        try f.wheel(rows);
        kept[i] = try f.top();
        anchors[i] = f.app.view.scroll_anchor;
        try T.expect(anchors[i].item_id != 0);
    }
    try T.expect(anchors[0].top_px != 0 or anchors[1].top_px != 0);
    for (0..5) |visit| {
        const i = visit % 2;
        try f.show_main(ids[i], firsts[i], 90);
        try f.expect_kept(kept[i], anchors[i]);
    }
}

test "session return: older pages load until the kept row is there, and no frame shows the end" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 200);
    try f.wheel(260);
    const kept = try f.top();
    const anchor = f.app.view.scroll_anchor;
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);

    try f.show_main("one", 150, 50);
    var from: u32 = 150;
    while (true) {
        try f.frame();
        if (f.app.view.seek == null) break;
        for (0..3) |_| {
            try T.expectEqualStrings("", try f.top());
            try f.frame();
        }
        try T.expect(from >= 50);
        try T.expectEqual(.older_items, std.meta.activeTag(f.app.intent));
        from -= 50;
        try f.older_page(from, 50);
    }
    try T.expect(from < 150);
    try f.expect_kept(kept, anchor);
}

test "session return: at the page limit the oldest loaded row shows, not the end" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 60);
    try f.wheel(40);
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);
    try f.show_main("one", 1000, 60);
    var from: u32 = 1000;
    var pages: u32 = 0;
    while (true) : (pages += 1) {
        try f.frame();
        if (f.app.view.seek == null) break;
        try T.expect(pages < timeline_view.AnchorSeek.PAGES_MAX);
        from -= 2;
        try f.older_page(from, 2);
    }
    try T.expectEqual(timeline_view.AnchorSeek.PAGES_MAX, pages);
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expectEqual(0, f.app.view.last_first);
    try T.expect(f.app.view.away);
    // The notice came: a new snapshot hides no row while the pages load again.
    try f.resync(1000, 60);
    try f.expect_first_row();
}

test "session return: a kept row that is gone gives the next row in time" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    const alloc = f.arena.allocator();
    const items = try make_chat_items(alloc, 0, 60);
    for (items, 0..) |*item, i| {
        item.at = try alloc.print("2026-12-23T10:{d:0>2}:00Z", .{i});
    }
    try f.show("one", items, null);
    try f.wheel(60);
    const row = f.app.view.line_at(f.app.view.last_first).row;
    try T.expect(row > 5 and row < 50);
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);
    const parts = [_][]const client.wire.Item{ items[0..row], items[row + 1 ..] };
    const left = try std.mem.concat(alloc, client.wire.Item, &parts);
    try f.show("one", left, null);
    _ = try f.t.settle(f.ctx, &f.app);
    const shown = f.app.view.line_at(f.app.view.last_first).row;
    try T.expectEqualStrings(items[row + 1].id, f.app.timeline.row(shown).id);
    try T.expect(f.app.view.away);
}

test "session return: a top row with no id keeps its place after older rows came" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    const alloc = f.arena.allocator();
    try f.show_main("probe", 40, 60);
    try f.wheel(60);
    const row = f.app.view.line_at(f.app.view.last_first).row;
    try T.expect(row > 5 and row < 50);
    const items = try make_chat_items(alloc, 40, 60);
    items[row].id = "";
    try f.show("one", items, null);
    try f.wheel(60);
    const kept = try f.top();
    const anchor = f.app.view.scroll_anchor;
    try T.expectEqual(row, f.app.view.line_at(f.app.view.last_first).row);
    try T.expectEqual(1, anchor.row_delta);
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);
    const longer = try make_chat_items(alloc, 0, 100);
    longer[40 + row].id = "";
    try f.show("one", longer, null);
    try f.expect_kept(kept, anchor);
}

test "session return: another window width keeps the row and its part of the text" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    const alloc = f.arena.allocator();
    const phrase = "the reader keeps this part of the answer ";
    const words: [60][phrase.len]u8 = @splat(phrase.*);
    const items = try make_chat_items(alloc, 0, 7);
    items[3].data = try std.json.parseFromSliceLeaky(
        std.json.Value,
        alloc,
        try alloc.print("{{\"text\":\"{s}\"}}", .{@as([]const u8, @ptrCast(&words))}),
        .{},
    );
    items[5].data = items[3].data;
    try f.show("one", items, null);
    try f.wheel(85);
    const kept = f.app.view.scroll_anchor;
    try T.expect(kept.line_offset > 3);
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);
    f.t.frame_metrics = .pixels(.{ .width = 1700, .height = 700 }, 1);
    try f.show("one", items, null);
    for (0..6) |_| {
        try f.frame();
        try T.expectEqual(kept.item_id, f.app.view.scroll_anchor.item_id);
        try T.expectEqual(kept.row_delta, f.app.view.scroll_anchor.row_delta);
    }
    const other = f.app.view.scroll_anchor;
    try T.expect(other.row_lines != kept.row_lines);
    try T.expectEqual(
        @as(u64, kept.line_offset) * other.row_lines / kept.row_lines,
        other.line_offset,
    );
}

test "session return: messages of the absence move the end, not a place above it" {
    const event = struct {
        fn of(alloc: std.mem.Allocator, seq: i64, item: client.wire.Item) !client.wire.Event {
            var out: std.Io.Writer.Allocating = .init(alloc);
            try std.json.Stringify.value(item, .{}, &out.writer);
            return .{
                .seq = seq,
                .session = "one",
                .type = .@"item.completed",
                .data = try std.json.parseFromSliceLeaky(
                    std.json.Value,
                    alloc,
                    out.written(),
                    .{},
                ),
            };
        }
    }.of;
    for ([_]bool{ true, false }) |scrolled| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        const alloc = f.arena.allocator();
        try f.show_main("one", 0, 60);
        if (scrolled) try f.wheel(30.4) else _ = try f.t.settle(f.ctx, &f.app);
        const kept = try f.top();
        const anchor = f.app.view.scroll_anchor;
        try f.show_main("two", 500, 20);
        _ = try f.t.settle(f.ctx, &f.app);
        // The warm timeline shows first; the missed events come after the subscribe reply.
        try f.show_main("one", 0, 60);
        try f.frame();
        const last = f.app.timeline.last_seq + 2;
        f.app.view.caught_up_seq = last;
        for (try make_chat_items(alloc, 60, 2), 0..) |item, i| {
            const seq = last - 1 + @as(i64, @intCast(i));
            _ = try f.app.timeline.apply(alloc, try event(alloc, seq, item));
        }
        if (scrolled) {
            try f.expect_kept(kept, anchor);
        } else {
            _ = try f.t.settle(f.ctx, &f.app);
            try T.expect(!f.app.view.away);
            try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 61") != null);
        }
        // A prompt that comes now moves only the view that is at the end.
        const prompt = (try make_chat_items(alloc, 62, 1))[0];
        _ = try f.app.timeline.apply(alloc, try event(alloc, last + 1, prompt));
        if (scrolled) {
            try f.expect_kept(kept, anchor);
            continue;
        }
        _ = try f.t.settle(f.ctx, &f.app);
        try T.expect(!f.app.view.away);
        try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 62") != null);
    }
}

test "session panel keep: a reload without the kept rows shows the nearest row, not the end" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{
        .{ .id = "alpha", .status = .idle },
        .{ .id = "beta", .status = .idle },
    });
    try app.set_current("alpha");
    const Visit = struct { first: u32, unseen_at: ?usize, last: []const u8, away: bool = false };
    const visits = [_]Visit{
        .{ .first = 0, .unseen_at = null, .last = "Main message 59" },
        // The window moved by 55 rows: the first unseen message is 60, at row 5.
        .{ .first = 55, .unseen_at = 6, .last = "Main message 114" },
        // The last seen message left the window.
        .{ .first = 200, .unseen_at = null, .last = "Main message 259" },
        // The kept row of a view in the middle left the window.
        .{ .first = 400, .unseen_at = null, .last = "Main message 400", .away = true },
    };
    for (visits, 0..) |visit, index| {
        const seq: i64 = @intCast(index + 1);
        if (index > 0) try app.switch_session("alpha", .existing);
        try app.timeline.load(alloc, .{
            .snapshot_seq = seq,
            .session = .{ .id = "alpha", .status = .idle, .last_seq = seq },
            .items = try make_chat_items(alloc, visit.first, 60),
        });
        _ = try t.settle(ctx, &app);
        try T.expectEqual(visit.unseen_at, app.view.unseen_at);
        try T.expect(std.mem.find(u8, t.recorded(), visit.last) != null);
        try T.expectEqual(visit.away, app.view.away);
        if (visit.first == 200) {
            app.view.away = true;
            app.view.last_first /= 2;
            app.view.restore_top = true;
            _ = try t.settle(ctx, &app);
            try T.expect(app.view.away);
        }
        try app.switch_session("beta", .existing);
        try app.timeline.load(alloc, .{
            .snapshot_seq = 1,
            .session = .{ .id = "beta", .status = .idle, .last_seq = 1 },
            .items = try make_chat_items(alloc, 900, 1),
        });
        _ = try t.settle(ctx, &app);
    }
}

test "session return: a queued prompt of the kept session does not move the view" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 90);
    try f.app.pending.reserve_prompt(gpa, "queued work");
    _ = f.app.pending.push("queued work");
    try f.wheel(21.3);
    const kept = try f.top();
    const anchor = f.app.view.scroll_anchor;
    // The queue of the host can come with the rows, or some frames after them.
    for ([_]u32{ 0, 3 }) |frames_before_queue| {
        try f.show_main("two", 200, 90);
        while (f.app.pending.count > 0) f.app.pending.remove(0, .remote);
        _ = try f.t.settle(f.ctx, &f.app);
        try f.show_main("one", 0, 90);
        while (f.app.pending.count > 0) f.app.pending.remove(0, .remote);
        for (0..frames_before_queue) |_| try f.frame();
        try f.app.pending.reserve_prompt(gpa, "queued work");
        _ = f.app.pending.push("queued work");
        try f.expect_kept(kept, anchor);
    }
}

test "session return: failed reads show the loaded rows, and the page brings the place" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 200);
    try f.wheel(260);
    const kept = try f.top();
    const anchor = f.app.view.scroll_anchor;
    for ([_]u32{ 1, timeline_view.View.OLDER_RETRY_LIMIT }) |failures| {
        try f.show_main("two", 500, 20);
        _ = try f.t.settle(f.ctx, &f.app);
        try f.show_main("one", 150, 50);
        for (0..failures) |n| {
            try f.expect_older_asked();
            if (n == 0) try T.expectEqualStrings("", try f.top());
            f.app.view.note_older_failed();
            for (0..3) |_| {
                try f.frame();
                try T.expect(std.mem.find(u8, try f.top(), "Main message 150") != null);
                // No read before the wait ends.
                try T.expect(f.app.intent != .older_items);
            }
            f.t.clock_ms += 60_000;
        }
        try f.expect_older_asked();
        try f.older_page(0, 150);
        try f.expect_kept(kept, anchor);
    }
}

const KeptPlace = struct { top: []const u8, anchor: timeline_view.ScrollAnchor };

/// The return to a kept place whose page did not come: the nearest loaded row shows.
fn show_without_place(f: *ReturnFrame) !KeptPlace {
    try f.show_main("one", 0, 200);
    try f.wheel(260);
    const kept: KeptPlace = .{ .top = try f.top(), .anchor = f.app.view.scroll_anchor };
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);
    try f.show_main("one", 150, 50);
    try f.expect_older_asked();
    f.app.view.note_older_failed();
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(std.mem.find(u8, try f.top(), "Main message 150") != null);
    return kept;
}

test "session return: a page that comes after the user scrolled does not move the view" {
    // A wheel down, and a wheel up that the first loaded row stops.
    for ([_]f32{ -5.3, 5 }) |rows| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        _ = try show_without_place(&f);
        try f.wheel(rows);
        const chosen = try f.top();
        try f.older_page(0, 150);
        try f.frame();
        try f.expect_kept(chosen, f.app.view.scroll_anchor);
    }
}

test "session return: a switch before the page comes keeps the place, not the row that shows" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    const kept = try show_without_place(&f);
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);
    try f.show_main("one", 0, 200);
    try f.expect_kept(kept.top, kept.anchor);
}

test "session return: a silent host shows the loaded rows early, with one notice" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 200);
    try f.wheel(260);
    const kept = try f.top();
    const anchor = f.app.view.scroll_anchor;
    try f.show_main("two", 500, 20);
    _ = try f.t.settle(f.ctx, &f.app);
    try f.show_main("one", 150, 50);
    try f.frame();
    try T.expectEqualStrings("", try f.top());
    try T.expectEqual(0, f.app.toasts.count);
    f.t.clock_ms += timeline_view.AnchorSeek.SHOW_MS;
    for (0..3) |_| {
        try f.frame();
        try T.expect(std.mem.find(u8, try f.top(), "Main message 150") != null);
        try T.expectEqual(1, f.app.toasts.count);
    }
    // The notice is there: a silent host does not wake the window four times each second.
    for (0..2) |_| {
        f.app.intent = .none;
        try f.frame();
    }
    f.app.intent = .none;
    f.t.clock_ms += 1000;
    for (0..2) |_| try f.frame();
    try T.expectEqual(.none, std.meta.activeTag(f.app.intent));
    f.t.clock_ms += timeline_view.AnchorSeek.SHOW_MS;
    try f.expect_older_asked();
    f.app.intent = .none;
    f.t.clock_ms += 1000;
    for (0..2) |_| try f.frame();
    try T.expectEqual(.none, std.meta.activeTag(f.app.intent));
    try f.older_page(0, 150);
    try f.expect_kept(kept, anchor);
}

test "session return: a resync keeps the rows that show, with no second notice" {
    // The new snapshot has the row that shows, or it starts after it.
    for ([_]u32{ 150, 170 }) |from| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        const kept = try show_without_place(&f);
        try T.expectEqual(1, f.app.toasts.count);
        f.app.toasts.count = 0;
        // The first page came, without the kept row.
        f.t.clock_ms += 60_000;
        try f.expect_older_asked();
        try f.older_page(145, 5);
        try f.frame();
        for (0..2) |_| {
            // The resync drops the page in flight: the view asks for it again at once.
            f.t.clock_ms += 60_000;
            try f.expect_older_asked();
            try f.resync(from, 200 - from);
            try f.expect_older_asked();
            try f.expect_first_row();
            f.app.view.note_older_failed();
            try f.frame();
            try T.expectEqual(0, f.app.toasts.count);
        }
        f.t.clock_ms += 60_000;
        try f.expect_older_asked();
        // A page without the kept row moves nothing, also when it has the row that showed first.
        const shown = try f.top();
        try f.older_page(145, from - 145);
        for (0..3) |_| {
            try f.frame();
            try T.expectEqualStrings(shown, try f.top());
        }
        try f.older_page(0, 145);
        try f.expect_kept(kept.top, kept.anchor);
    }
}

test "session return: a resync after the last failed read hides no row and shows no notice" {
    // The host sends the snapshot in a resync, or after a new connection.
    for (std.enums.values(enum { resync, reconnect })) |way| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        _ = try show_without_place(&f);
        f.app.toasts.count = 0;
        for (0..2) |_| {
            while (f.app.view.seek != null) {
                f.t.clock_ms += 60_000;
                try f.expect_older_asked();
                f.app.view.note_older_failed();
                try f.frame();
            }
            // A late page above the rows that show: the kept line is not the first one.
            try f.older_page(145, 5);
            for (0..2) |_| try f.frame();
            switch (way) {
                .resync => try f.resync(170, 30),
                .reconnect => {
                    try f.show_main("one", 170, 30);
                    f.app.view.restore_scroll_anchor();
                },
            }
            try f.expect_first_row();
            try T.expectEqual(0, f.app.toasts.count);
        }
    }
}

test "session return: a press on the notice does not cancel the return" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    // With no right panel the notice is over the end of the list.
    f.app.panels.hidden.set(.right, true);
    const kept = try show_without_place(&f);
    const notice = f.ctx.box_of(f.ctx.find_tag("toasts") orelse return error.NoNotice) orelse
        return error.NoNotice;
    const list = f.ctx.box_of(f.ctx.find_tag("timeline") orelse return error.NoList) orelse
        return error.NoList;
    const at = notice.center();
    try T.expect(list.contains(at));
    try f.t.click(at);
    _ = try f.t.settle(f.ctx, &f.app);
    try f.older_page(0, 150);
    try f.expect_kept(kept.top, kept.anchor);
}

test "session return: a press, a key or a jump of the user ends the return" {
    for (std.enums.values(enum { press, key, jump, jump_to_match })) |gesture| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        _ = try show_without_place(&f);
        switch (gesture) {
            .press => try f.t.click(.{ .x = 600, .y = 200 }),
            .key => {
                f.app.focus = .timeline;
                try f.t.press_key(.up, .{});
            },
            .jump => f.app.view.goto_row(20),
            .jump_to_match => f.app.view.goto(f.ctx, &f.app.timeline, 20, 0, 4, false),
        }
        _ = try f.t.settle(f.ctx, &f.app);
        try T.expect(f.app.view.seek == null);
        const chosen = try f.top();
        try f.older_page(0, 150);
        for (0..4) |_| try f.frame();
        try T.expectEqualStrings(chosen, try f.top());
    }
}

test "session return: a jump beside an old pointed cursor ends the return" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 200);
    _ = try f.t.settle(f.ctx, &f.app);
    // The click puts the cursor on a message; the wheel then leaves that message.
    try f.t.click(.{ .x = 600, .y = 200 });
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(f.app.view.cursor_pointed);
    try f.wheel(260);
    try f.resync(150, 50);
    try f.expect_older_asked();
    f.app.view.note_older_failed();
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(f.app.view.seek != null);
    try T.expect(f.app.view.cursor_pointed);
    f.app.view.goto_row(20);
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(f.app.view.seek == null);
    const chosen = try f.top();
    try f.older_page(0, 150);
    for (0..4) |_| try f.frame();
    try T.expectEqualStrings(chosen, try f.top());
}

test "session return: after the last failed read the nearest row stays, with one notice" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    _ = try show_without_place(&f);
    try T.expectEqual(1, f.app.toasts.count);
    const toast = f.app.toasts.items()[0].text();
    try T.expect(std.mem.find(u8, toast, "Your place in this chat did not load") != null);
    const nearest = try f.top();
    const anchor = f.app.view.scroll_anchor;
    f.app.toasts.count = 0;
    for (0..timeline_view.View.OLDER_RETRY_LIMIT) |_| {
        f.t.clock_ms += 60_000;
        try f.expect_older_asked();
        f.app.view.note_older_failed();
        try f.expect_kept(nearest, anchor);
    }
    try T.expect(f.app.view.seek == null);
    try T.expectEqual(0, f.app.toasts.count);
    // A late page goes above the rows that show.
    try f.older_page(0, 150);
    try f.frame();
    try f.expect_kept(nearest, f.app.view.scroll_anchor);
}

test "own send: only the send of the user moves a scrolled chat to the end" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 90);
    try f.wheel(21.3);
    const kept = try f.top();
    const anchor = f.app.view.scroll_anchor;
    // A queued prompt starts, or another client sends one.
    try f.prompt_comes(91);
    try f.expect_kept(kept, anchor);
    // The send of the user goes to the end, and the view follows the next prompt there.
    try queue_link.enqueue_text(&f.app, "one", "own prompt", .queue);
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(!f.app.view.away);
    try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 90") != null);
    try f.prompt_comes(92);
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(!f.app.view.away);
    try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 91") != null);
}

test "own send: a chat that the keys scrolled stays for the prompt of another client" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 90);
    _ = try f.t.settle(f.ctx, &f.app);
    f.app.focus = .timeline;
    for (0..40) |_| {
        try f.t.press_key(.up, .{});
        _ = try f.t.settle(f.ctx, &f.app);
    }
    const kept = try f.top();
    const cursor = f.app.view.cursor;
    try T.expectEqual(50, cursor);
    try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 89") == null);
    try f.prompt_comes(91);
    for (0..6) |_| {
        try f.frame();
        try T.expectEqualStrings(kept, try f.top());
    }
    try T.expectEqual(cursor, f.app.view.cursor);
    try queue_link.enqueue_text(&f.app, "one", "own prompt", .queue);
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expectEqual(null, f.app.view.cursor);
    try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 90") != null);
}

test "own send: a keyboard cursor does not stop the follow of a view at the end" {
    for (std.enums.values(enum { keys_then_wheel, one_key, jump_then_wheel })) |way| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        try f.show_main("one", 0, 90);
        _ = try f.t.settle(f.ctx, &f.app);
        f.app.focus = .timeline;
        if (way == .jump_then_wheel) f.app.view.goto_row(20);
        const presses: u32 = switch (way) {
            .keys_then_wheel => 40,
            .one_key => 1,
            .jump_then_wheel => 0,
        };
        for (0..presses) |_| {
            try f.t.press_key(.up, .{});
            _ = try f.t.settle(f.ctx, &f.app);
        }
        _ = try f.t.settle(f.ctx, &f.app);
        if (way != .one_key) {
            try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 89") == null);
            try f.t.push(.{ .wheel = .{
                .position = .{ .x = 600, .y = 200 },
                .delta = .{ .x = 0, .y = 1000 },
            } });
            _ = try f.t.settle(f.ctx, &f.app);
        }
        try T.expect(f.app.view.cursor != null);
        try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 89") != null);
        try f.prompt_comes(91);
        _ = try f.t.settle(f.ctx, &f.app);
        try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 90") != null);
        try T.expectEqual(null, f.app.view.cursor);
        try T.expect(!f.app.view.away);
    }
}

test "own send: a jump and a small move up keep the place beside a keyboard cursor" {
    for (std.enums.values(enum { jump, small_wheel })) |way| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        try f.show_main("one", 0, 90);
        _ = try f.t.settle(f.ctx, &f.app);
        f.app.focus = .timeline;
        try f.t.press_key(.up, .{});
        _ = try f.t.settle(f.ctx, &f.app);
        if (way == .small_wheel) {
            try f.t.push(.{ .wheel = .{
                .position = .{ .x = 600, .y = 200 },
                .delta = .{ .x = 0, .y = -1 },
            } });
            _ = try f.t.settle(f.ctx, &f.app);
        }
        const kept = try f.top();
        try T.expectEqual(89, f.app.view.cursor);
        try f.prompt_comes(91);
        // The jump comes in the frame that shows the new prompt.
        if (way == .jump) f.app.view.goto_row(20);
        _ = try f.t.settle(f.ctx, &f.app);
        switch (way) {
            .jump => {
                try T.expectEqual(20, f.app.view.cursor);
                try T.expect(f.app.view.away);
            },
            .small_wheel => try T.expectEqualStrings(kept, try f.top()),
        }
        try T.expect(std.mem.find(u8, f.t.recorded(), "Main message 90") == null);
    }
}

test "own send: a jump wins over a new prompt that makes the scroll bar appear" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.show_main("one", 0, 2);
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(!f.app.view.has_vbar);
    try T.expect(f.app.view.at_tail);
    try T.expectEqual(null, f.app.view.cursor);
    const first = try f.top();
    try T.expect(first.len > 0);
    try f.prompt_comes(60);
    f.app.view.goto_row(0);
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(f.app.view.has_vbar);
    try T.expectEqual(0, f.app.view.last_first);
    try T.expectEqualStrings(first, try f.top());
}

/// Session "one" with a failed script call as item 88 of `count`.
fn show_script_chat(f: *ReturnFrame, count: u32) !void {
    const arena = f.arena.allocator();
    const items = try make_chat_items(arena, 0, count);
    items[88].kind = .tool_call;
    items[88].status = .failed;
    items[88].data = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"tool\":\"codemode\",\"args\":{\"code\":\"local a = 1\\nlocal b = 2\\nlocal c = 3\\nlocal d = 4\"},\"error\":\"one\"}",
        .{},
    );
    return f.show("one", items, null);
}

fn script_title(f: *ReturnFrame) !titan.event.Point {
    _ = try titan.renderer.run_frame(f.ctx, &f.t, &f.app);
    if (f.ctx.find_tag("script_head")) |id| {
        if (f.ctx.box_of(id)) |box| {
            return .{ .x = box.x + 24, .y = box.y + box.height / 2 };
        }
    }
    return error.ScriptNotShown;
}

test "own send: a click on a script card and its Copy keep who holds the view" {
    for (std.enums.values(enum { no_cursor, pointed, keyed })) |start| {
        var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
        defer f.deinit();
        try show_script_chat(&f, 90);
        _ = try f.t.settle(f.ctx, &f.app);
        switch (start) {
            .no_cursor => {},
            .pointed => try f.t.click(.{ .x = 600, .y = 200 }),
            .keyed => {
                f.app.focus = .timeline;
                try f.t.press_key(.up, .{});
            },
        }
        _ = try f.t.settle(f.ctx, &f.app);
        try f.t.click(try script_title(&f));
        _ = try f.t.settle(f.ctx, &f.app);
        const view = &f.app.view;
        try T.expect(view.open.isSet(88));
        const cursor: ?u32 = if (start == .no_cursor) null else 88;
        try T.expectEqual(cursor, view.cursor);
        try T.expectEqual(start == .pointed, view.cursor_pointed);
        try f.t.move_to(f.ctx, "script_head");
        _ = try f.t.settle(f.ctx, &f.app);
        try f.t.click(try Testing.center_of(f.ctx, "code_copy"));
        _ = try f.t.settle(f.ctx, &f.app);
        try T.expectEqualStrings("local a = 1\nlocal b = 2\nlocal c = 3\nlocal d = 4", f.t.clipboard_text());
        try T.expectEqual(cursor, view.cursor);
        try T.expectEqual(start == .pointed, view.cursor_pointed);
        // The open card is taller: a key cursor keeps the row, and the end leaves the view.
        try T.expectEqual(start != .keyed, view.at_tail);
        const kept = try f.top();
        try show_script_chat(&f, 91);
        _ = try f.t.settle(f.ctx, &f.app);
        const newest = std.mem.find(u8, f.t.recorded(), "Main message 90") != null;
        try T.expectEqual(start != .keyed, newest);
        if (start == .keyed) try T.expectEqualStrings(kept, try f.top());
    }
}

test "session return: a switch from a running session to an idle one is not a finished run" {
    var f: ReturnFrame = .{ .ctx = try titan.Context.create(gpa, .{}) };
    defer f.deinit();
    try f.app.switch_session("one", .existing);
    try f.app.timeline.load(f.arena.allocator(), .{
        .snapshot_seq = 1,
        .session = .{ .id = "one", .status = .running, .last_seq = 1 },
        .items = try make_chat_items(f.arena.allocator(), 0, 20),
    });
    f.app.timeline.turn_status = .running;
    f.seq = 1;
    _ = try f.t.settle(f.ctx, &f.app);
    try T.expect(f.app.turn_running());
    try f.show_main("two", 200, 20);
    for (0..4) |_| {
        try f.frame();
        try T.expect(!f.app.turn_running());
        try T.expectEqual(0, f.app.notify_watch.done_at);
        try T.expect(f.app.pending_alert == null);
        f.t.clock_ms += 10_000;
    }
}
