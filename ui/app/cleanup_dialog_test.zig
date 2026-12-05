//! Tests for the worker cleanup modal: shortcut blocking, run deduplication,
//! discard preview formatting, resolve result toasts, and multi-worker selection.

const std = @import("std");
const ymui = @import("ymui");
const app_file = @import("app.zig");
const CleanupDialog = @import("CleanupDialog.zig");

const testing = std.testing;
const App = app_file.App;
const Context = ymui.Context;

// reference: src/gui/app_cleanup_test.odin:25
test "cleanup dialog: open modal blocks session shortcuts and restores them on close" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    app.cleanup.open_worker(.{
        .id = "w1",
        .label = "Fix auth",
        .result = "needs you: dirty worktree",
        .needs_you = true,
        .dirty = true,
        .reclaimable_bytes = 4 * 1024 * 1024,
    });
    const sidebar_before = app.panels.shown(.left);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Fix auth") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "dirty worktree") != null);

    // Cmd+B (sidebar toggle) is blocked while the cleanup modal is open.
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'b', .mods = .{ .super = true } } });
    _ = try ymui.renderer.run_frame(ctx, &t, &app);
    try testing.expectEqual(sidebar_before, app.panels.shown(.left));
    try testing.expect(app.cleanup.open);

    // Escape closes the modal and restores shortcuts.
    try t.push(.{ .key = .{ .code = .escape } });
    _ = try ymui.renderer.run_frame(ctx, &t, &app);
    try testing.expect(!app.cleanup.open);
}

// reference: src/gui/main.odin:841 (Open_Worker opens wcu_open_worker for a needs_you worker);
//   git grep wcu_open_worker a0301b53d -- 'src/gui/*_test.odin' finds no test of it.
test "cleanup dialog: opening a worker whose cleanup waits for you opens the modal" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");
    try app.workers.update(.{
        .session = "yw_1",
        .state = "done",
        .name = "Tune the parser",
        .needs_you = true,
        .result = "needs you: two dirty files",
    });
    try app.workers.update(.{ .session = "yw_2", .state = "running", .name = "Drop the cache" });

    app.open_worker(0);
    try testing.expect(app.cleanup.open);
    try testing.expectEqual(@as(u32, 1), app.cleanup.run_count);
    try testing.expectEqualStrings("yw_1", app.cleanup.items()[0].id());
    try testing.expectEqualStrings("two dirty files", app.cleanup.items()[0].why());
    try testing.expectEqual(@as(?u32, null), app.active_worker_tab());

    app.cleanup.close();
    app.open_worker(1);
    try testing.expect(!app.cleanup.open);
    try testing.expect(app.active_worker_tab() != null);
}

// reference: src/gui/app_cleanup.odin:222
test "cleanup dialog: add_run deduplicates, strips prefix, and filters by project" {
    var k: CleanupDialog = .{};
    const w1: CleanupDialog.WorkerInput = .{
        .id = "r1",
        .label = "Refactor parser",
        .result = "needs you: 2 uncommitted files",
        .project_dir = "/proj/a",
        .needs_you = true,
    };
    const w2: CleanupDialog.WorkerInput = .{
        .id = "r2",
        .label = "Add tests",
        .result = "unmerged commits",
        .project_dir = "/proj/b",
        .needs_you = true,
    };
    const w3: CleanupDialog.WorkerInput = .{
        .id = "r3",
        .label = "gamma",
        .project_dir = "/proj/a",
        .needs_you = false,
    };

    k.add_run(w1);
    k.add_run(w1); // duplicate ignored
    try testing.expectEqual(@as(usize, 1), k.items().len);
    try testing.expectEqualStrings("Refactor parser", k.items()[0].label());
    try testing.expectEqualStrings("2 uncommitted files", k.items()[0].why());

    const all = [_]CleanupDialog.WorkerInput{ w1, w2, w3 };
    var out: [CleanupDialog.RUNS_MAX]CleanupDialog.WorkerInput = undefined;
    try testing.expectEqual(@as(usize, 1), CleanupDialog.waiting_in(&all, "/proj/a", &out).len);
    try testing.expectEqual(@as(usize, 1), CleanupDialog.waiting_in(&all, "/proj/b", &out).len);
    try testing.expectEqual(@as(usize, 2), CleanupDialog.waiting_in(&all, "", &out).len);
}

// reference: src/gui/app_cleanup.odin:60
test "cleanup dialog: discard plan formats trees/artefacts and ignores stale gen" {
    var k: CleanupDialog = .{};
    k.open_worker(.{ .id = "r1", .label = "Lane 1", .needs_you = true });
    k.start(.plan);
    const req = k.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.plan, req.action);
    try testing.expectEqual(@as(u32, 1), req.count);
    try testing.expectEqualStrings("r1", req.id_at(0));

    // Stale generation is ignored.
    k.apply_plan(req.generation + 99, &.{}, &.{}, "");
    try testing.expectEqual(CleanupDialog.PlanState.reading, k.plan_state);

    // Matching generation populates formatted lines.
    const trees = [_]CleanupDialog.DiscardTree{
        .{ .path = "/wt/a", .branch = "feat/a" },
        .{ .path = "/wt/b", .branch = "" },
    };
    const arts = [_][]const u8{"2 unmerged commits"};
    k.apply_plan(req.generation, &trees, &arts, "");
    try testing.expectEqual(CleanupDialog.PlanState.ready, k.plan_state);
    try testing.expectEqual(@as(u32, 3), k.plan_line_count);
    try testing.expectEqualStrings("worktree /wt/a and branch feat/a", k.plan_lines[0].text());
    try testing.expectEqualStrings("worktree /wt/b", k.plan_lines[1].text());
    try testing.expectEqualStrings("2 unmerged commits", k.plan_lines[2].text());

    // Closing retires generation so late replies are ignored.
    k.close();
    try testing.expect(!k.open);
    try testing.expectEqual(CleanupDialog.PlanState.idle, k.plan_state);
}

// reference: src/gui/app_cleanup.odin:184
test "cleanup dialog: resolve results produce exact toast messages and close modal" {
    const cases = [_]struct {
        action: CleanupDialog.Action,
        failed: []const u8,
        want_toast: []const u8,
        want_failed: bool,
    }{
        .{
            .action = .keep,
            .failed = "",
            .want_toast = "Kept: its files stay",
            .want_failed = false,
        },
        .{
            .action = .retry,
            .failed = "",
            .want_toast = "Cleaned up",
            .want_failed = false,
        },
        .{
            .action = .discard,
            .failed = "",
            .want_toast = "Discarded",
            .want_failed = false,
        },
        .{
            .action = .retry,
            .failed = "busy lock",
            .want_toast = "Cleanup: busy lock",
            .want_failed = true,
        },
    };

    for (cases) |c| {
        var k: CleanupDialog = .{};
        k.open_worker(.{ .id = "r1", .label = "Lane 1", .needs_you = true });
        k.act(c.action);
        const req = k.take_request() orelse return error.TestUnexpectedResult;
        try testing.expect(k.busy());
        k.apply_result(req.generation, &.{"r1"}, c.failed);
        const res = k.tick();
        try testing.expect(res.finished);
        try testing.expectEqual(c.want_failed, res.failed);
        try testing.expectEqualStrings(c.want_toast, res.toast_text());
        try testing.expectEqual(@as(u32, 1), res.ended_count);
        try testing.expectEqualStrings("r1", res.ended_at(0));
        try testing.expect(!k.open);
    }
}

// reference: src/gui/app_cleanup.odin:287
test "cleanup dialog: modal draws single worker, confirm, selection, and size" {
    const gpa = testing.allocator;
    const Screen = struct {
        cleanup: CleanupDialog = .{},

        pub fn run(self: *@This(), ctx: *Context) ymui.context.Error!void {
            try self.cleanup.draw(ctx);
        }
    };
    var screen: Screen = .{};
    const workers = [_]CleanupDialog.WorkerInput{
        .{
            .id = "r1",
            .label = "Worker A",
            .result = "dirty worktree",
            .project_dir = "/p",
            .needs_you = true,
            .dirty = true,
            .reclaimable_bytes = 2 * 1024 * 1024,
        },
        .{
            .id = "r2",
            .label = "Worker B",
            .result = "unmerged branch",
            .project_dir = "/p",
            .needs_you = true,
            .unmerged = true,
            .reclaimable_bytes = 3 * 1024 * 1024,
        },
    };
    screen.cleanup.open_project(&workers, "/p");
    try testing.expectEqual(@as(u64, 5 * 1024 * 1024), screen.cleanup.selected_reclaimable_bytes());

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Clean up workers") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Worker A") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Worker B") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Reclaimable:") != null);

    // Toggle first item off -> reclaimable size drops to 3 MB.
    try t.click_tag(ctx, "wcu_run_select");
    _ = try ymui.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(!screen.cleanup.runs[0].selected);
    try testing.expectEqual(@as(u64, 3 * 1024 * 1024), screen.cleanup.selected_reclaimable_bytes());

    // Single-worker modal offers Discard changes... -> confirm stage -> Esc goes back.
    screen.cleanup.open_worker(workers[1]);
    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Cleanup waits for you") != null);
    try t.click_tag(ctx, "wcu_discard");
    _ = try ymui.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(screen.cleanup.confirm);
    const plan_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.plan, plan_req.action);
    try testing.expectEqual(@as(u32, 1), plan_req.count);
    try testing.expectEqualStrings("r2", plan_req.id_at(0));

    // Back from discard confirm returns to main cleanup view without closing modal.
    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Discard its changes?") != null);
    try t.push(.{ .key = .{ .code = .escape } });
    _ = try ymui.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(screen.cleanup.open);
    try testing.expect(!screen.cleanup.confirm);
}

// Per-worker rows in the cleanup dialog: each waiting worker has Keep files / Retry cleanup /
// Discard changes…, while Keep all / Retry all stay for the group.
test "cleanup dialog: per-worker rows draw actions and keep group actions" {
    const gpa = testing.allocator;
    const Screen = struct {
        cleanup: CleanupDialog = .{},

        pub fn run(self: *@This(), ctx: *Context) ymui.context.Error!void {
            try self.cleanup.draw(ctx);
        }
    };
    var screen: Screen = .{};
    const workers = [_]CleanupDialog.WorkerInput{
        .{
            .id = "yr_3",
            .label = "worker: Drop the cache",
            .result = "- /wt/yr-3 (branch b3) has uncommitted changes",
            .project_dir = "/p",
            .needs_you = true,
        },
        .{
            .id = "yr_1",
            .label = "worker: Tune the parser",
            .result = "- /wt/yr-1 (branch b1) has uncommitted changes\n" ++
                "- and a second line of why",
            .project_dir = "/p",
            .needs_you = true,
        },
    };
    screen.cleanup.open_project(&workers, "/p");

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const frame = t.recorded();
    try testing.expect(std.mem.indexOf(u8, frame, "worker: Drop the cache") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "worker: Tune the parser") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "and a second line of why") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Keep files") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Retry cleanup") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Discard changes…") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Keep all") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Retry all") != null);

    // Clicking Keep files on row 1 sends keep for yr_1 only.
    try t.click_tag(ctx, "wcu_keep_1");
    _ = try ymui.renderer.run_frame(ctx, &t, &screen);
    const keep_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.keep, keep_req.action);
    try testing.expectEqual(@as(u32, 1), keep_req.count);
    try testing.expectEqualStrings("yr_1", keep_req.id_at(0));

    // Reset busy state and click Retry cleanup on row 0 -> sends retry for yr_3 only.
    screen.cleanup.apply_result(keep_req.generation, &.{"yr_1"}, "");
    _ = screen.cleanup.tick();
    screen.cleanup.open_project(&workers, "/p");
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "wcu_retry_0");
    _ = try ymui.renderer.run_frame(ctx, &t, &screen);
    const retry_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.retry, retry_req.action);
    try testing.expectEqual(@as(u32, 1), retry_req.count);
    try testing.expectEqualStrings("yr_3", retry_req.id_at(0));
}

// Per-worker Discard asks "Discard its changes?" and confirms discard for that worker only.
test "cleanup dialog: per-worker discard confirms and targets that worker only" {
    const gpa = testing.allocator;
    const Screen = struct {
        cleanup: CleanupDialog = .{},

        pub fn run(self: *@This(), ctx: *Context) ymui.context.Error!void {
            try self.cleanup.draw(ctx);
        }
    };
    var screen: Screen = .{};
    const workers = [_]CleanupDialog.WorkerInput{
        .{
            .id = "yr_3",
            .label = "worker: Drop the cache",
            .result = "- /wt/yr-3 has uncommitted changes",
            .project_dir = "/p",
            .needs_you = true,
        },
        .{
            .id = "yr_1",
            .label = "worker: Tune the parser",
            .result = "- /wt/yr-1 has uncommitted changes",
            .project_dir = "/p",
            .needs_you = true,
        },
    };
    screen.cleanup.open_project(&workers, "/p");

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "wcu_discard_1");
    _ = try ymui.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(screen.cleanup.confirm);
    const plan_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.plan, plan_req.action);
    try testing.expectEqual(@as(u32, 1), plan_req.count);
    try testing.expectEqualStrings("yr_1", plan_req.id_at(0));

    screen.cleanup.apply_plan(
        plan_req.generation,
        &.{.{ .path = "/wt/yr-1", .branch = "b1" }},
        &.{},
        "",
    );
    _ = try t.settle(ctx, &screen);
    const confirm_frame = t.recorded();
    try testing.expect(std.mem.indexOf(u8, confirm_frame, "Discard its changes?") != null);
    try testing.expect(std.mem.indexOf(u8, confirm_frame, "worker: Tune the parser") != null);
    try testing.expect(std.mem.indexOf(u8, confirm_frame, "worker: Drop the cache") == null);

    try t.click_tag(ctx, "wcu_discard_btn");
    _ = try ymui.renderer.run_frame(ctx, &t, &screen);
    const discard_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.discard, discard_req.action);
    try testing.expectEqual(@as(u32, 1), discard_req.count);
    try testing.expectEqualStrings("yr_1", discard_req.id_at(0));
}
