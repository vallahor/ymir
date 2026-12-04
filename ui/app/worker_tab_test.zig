//! The worker tab rules: a tab opens only when the user selects its worker, leaving an
//! unpinned tab closes it, and only a supervisor or an oracle shows a role icon.
const std = @import("std");
const ymui = @import("ymui");
const client = @import("ymir_client");
const App = @import("app.zig").App;
const T = std.testing;
const gpa = T.allocator;
const Testing = ymui.testing.Testing;
const Icon = ymui.command.Icon;
const worker_tabs = @import("worker_tabs.zig");

/// The icons drawn inside the box of `tag`, in draw order; at most `out.len`.
fn icons_in(ctx: *ymui.Context, tag: []const u8, out: []Icon) ![]Icon {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    var count: usize = 0;
    for (ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        if (data.icon == .none) continue;
        const center: ymui.metrics.Point = .{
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

test "worker tab: the active command shows elapsed seconds and clears on completion" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_current("root");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const run = try std.json.parseFromSliceLeaky(client.wire.WorkerInfo, arena.allocator(),
        \\{"session":"w_run","state":"running","activity":"tool",
        \\ "running_tool":{"call":"zig build","since_ms":10000}}
    , .{ .ignore_unknown_fields = true });
    try app.update_worker(run);
    app.open_worker(0);
    app.wall_ms = 52_000;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "42s · zig build") != null);
    app.wall_ms += 1000;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "43s · zig build") != null);
    try app.update_worker(.{ .session = "w_run", .state = "running" });
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "zig build") == null);
}

fn has(icons: []const Icon, icon: Icon) bool {
    return std.mem.findScalar(Icon, icons, icon) != null;
}

// no reference test: the user asked on 2026-12-02 that a worker tab opens only on selection;
// the reference opens running workers by themselves (src/gui/app_workers.odin, wtab_adopt).
test "worker tab rules: a running worker opens no tab until the user selects it" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try T.expect(!app.load_workers(&.{.{ .session = "w_run", .state = "running" }}));
    try T.expectEqual(0, app.worker_tab_count());
    try app.update_worker(.{ .session = "w_run", .state = "running" });
    try app.update_worker(.{ .session = "w_new", .state = "running" });
    try T.expectEqual(0, app.worker_tab_count());
    app.open_worker(1);
    try T.expectEqual(1, app.worker_tab_count());
    try T.expectEqualStrings("w_new", app.worker_tab_id(0));
}

// no reference test: the user asked on 2026-12-02 that leaving an unpinned worker tab closes
// it; the reference keeps the preview tab (src/gui/app_tabs.odin, center_tab_go).
test "worker tab rules: leaving an unpinned tab closes it, a pinned tab stays" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.update_worker(.{ .session = "w_a", .state = "running" });
    try app.update_worker(.{ .session = "w_b", .state = "done" });
    // Back to Main closes the unpinned tab.
    app.open_worker(0);
    try T.expectEqual(1, app.worker_tab_count());
    app.activate_worker_tab(null);
    try T.expectEqual(0, app.worker_tab_count());
    // A pinned tab stays when the user goes back to Main.
    app.open_worker(0);
    app.toggle_worker_tab_pin(0);
    app.activate_worker_tab(null);
    try T.expectEqual(1, app.worker_tab_count());
    try T.expect(app.worker_tab_pinned(0));
    // Going from an unpinned tab to another tab closes the unpinned one.
    app.open_worker(1);
    try T.expectEqual(2, app.worker_tab_count());
    try T.expectEqual(1, app.active_worker_tab());
    app.activate_worker_tab(0);
    try T.expectEqual(1, app.worker_tab_count());
    try T.expectEqualStrings("w_a", app.worker_tab_id(0));
    try T.expectEqual(0, app.active_worker_tab());
    // Going from a pinned tab to another worker keeps the pinned tab.
    app.open_worker(1);
    try T.expectEqual(2, app.worker_tab_count());
    try T.expect(app.worker_tab_pinned(0));
    try T.expectEqualStrings("w_b", app.worker_tab_id(app.active_worker_tab().?));
}

// reference: src/gui/app_worker_metadata.odin:10-19 (Supervisor -> Diamond) and
// src/gui/app_tabs.odin:377-383; the user removed the plain worker's square on 2026-12-02.
test "worker tab rules: a plain worker has no role icon, a supervisor has the diamond" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const rows = try std.json.parseFromSliceLeaky(
        []client.wire.WorkerInfo,
        arena.allocator(),
        \\[{"session":"w_plain","state":"running","role":"worker"},
        \\ {"session":"w_sup","state":"running","agent":"worker","role":"supervisor"},
        \\ {"session":"w_oracle","state":"running","role":"oracle"}]
    ,
        .{},
    );
    try T.expect(!app.load_workers(rows));
    for (0..3) |i| {
        app.open_worker(@intCast(i));
        app.toggle_worker_tab_pin(@intCast(i));
    }
    _ = try t.settle(ctx, &app);
    var buffer: [64]Icon = undefined;
    // Tabs: no square anywhere; the supervisor's diamond; the oracle keeps its icon.
    const plain_tab = try icons_in(ctx, "worker_tab_0", &buffer);
    try T.expect(!has(plain_tab, .square));
    try T.expect(!has(plain_tab, .diamond));
    try T.expect(has(try icons_in(ctx, "worker_tab_1", &buffer), .diamond));
    try T.expect(has(try icons_in(ctx, "worker_tab_2", &buffer), .box));
    try T.expect(!has(try icons_in(ctx, "center_tabs", &buffer), .square));
    // Sidebar rows: the plain worker shows only the arrow; the others add their role icon.
    const plain_row = try icons_in(ctx, "child_0_0", &buffer);
    try T.expectEqual(1, plain_row.len);
    try T.expectEqual(.corner_down_right, plain_row[0]);
    try T.expect(has(try icons_in(ctx, "child_0_1", &buffer), .diamond));
    try T.expect(has(try icons_in(ctx, "child_0_2", &buffer), .box));
}

// no reference test: the reference has no dock (git grep -n -i dock_open a0301b53d -- src/gui);
//   a dock Worker panel with no active tab shows the first open tab, timeline included.
test "worker tab rules: the dock Worker panel with no active tab draws the timeline" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    try app.set_current("root");
    try T.expect(!app.load_workers(&.{.{ .session = "w_run", .state = "running" }}));
    app.open_worker(0);
    app.toggle_worker_tab_pin(0);
    app.activate_worker_tab(null);
    try T.expectEqual(1, app.worker_tab_count());
    app.dock_open(.worker, app.dock.find(.views).leaf);
    _ = try t.settle(ctx, &app);
    var buffer: [worker_tabs.EMPTY_TEXT_BYTES_MAX]u8 = undefined;
    const empty = app.worker_empty_text(&buffer);
    try T.expect(empty.len > 0);
    try T.expect(std.mem.find(u8, t.recorded(), empty) != null);
}

// no reference test: the reference has no dock (git grep -n -i dock_open a0301b53d -- src/gui);
//   with no open worker tab, which is the normal state now, the panel says so.
test "worker tab rules: the dock Worker panel with no open tab shows no worker" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    try app.set_current("root");
    try T.expect(!app.load_workers(&.{.{ .session = "w_run", .state = "running" }}));
    try T.expectEqual(0, app.worker_tab_count());
    app.dock_open(.worker, app.dock.find(.views).leaf);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "No worker open") != null);
}
