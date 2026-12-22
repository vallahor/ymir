//! Tests for the subagent cleanup modal: shortcut blocking, run deduplication,
//! discard preview formatting, resolve result toasts, and multi-subagent selection.

const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const app_file = @import("../../app.zig");
const CleanupDialog = @import("CleanupDialog.zig");

const testing = std.testing;
const App = app_file.App;
const Context = titan.Context;

// reference: src/gui/app_cleanup_test.odin:25
test "cleanup dialog: open modal blocks session shortcuts and restores them on close" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    app.cleanup.open_subagent(.{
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
    _ = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expectEqual(sidebar_before, app.panels.shown(.left));
    try testing.expect(app.cleanup.open);

    // Escape closes the modal and restores shortcuts.
    try t.push(.{ .key = .{ .code = .escape } });
    _ = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expect(!app.cleanup.open);
}

// reference: src/gui/main.odin:841 (Open_Subagent opens wcu_open_subagent for needs_you);
//   git grep wcu_open_subagent a0301b53d -- 'src/gui/*_test.odin' finds no test of it.
test "cleanup dialog: opening a subagent whose cleanup waits for you opens the modal" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");
    try app.subagents.update(.{
        .session = "yw_1",
        .state = "done",
        .name = "Tune the parser",
        .needs_you = true,
        .result = "needs you: two dirty files",
    });
    try app.subagents.update(.{ .session = "yw_2", .state = "running", .name = "Drop the cache" });

    app.open_subagent(0);
    try testing.expect(app.cleanup.open);
    try testing.expectEqual(@as(u32, 1), app.cleanup.run_count);
    try testing.expectEqualStrings("yw_1", app.cleanup.items()[0].id());
    try testing.expectEqualStrings("two dirty files", app.cleanup.items()[0].why());
    try testing.expectEqual(@as(?u32, null), app.active_subagent_tab());

    app.cleanup.close();
    app.open_subagent(1);
    try testing.expect(!app.cleanup.open);
    try testing.expect(app.active_subagent_tab() != null);
}

// reference: src/gui/app_cleanup.odin:222
test "cleanup dialog: add_run deduplicates, strips prefix, and filters by project" {
    var k: CleanupDialog = .{};
    const w1: CleanupDialog.SubagentInput = .{
        .id = "r1",
        .label = "Refactor parser",
        .result = "needs you: 2 uncommitted files",
        .project_dir = "/proj/a",
        .needs_you = true,
    };
    const w2: CleanupDialog.SubagentInput = .{
        .id = "r2",
        .label = "Add tests",
        .result = "unmerged commits",
        .project_dir = "/proj/b",
        .needs_you = true,
    };
    const w3: CleanupDialog.SubagentInput = .{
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

    const all = [_]CleanupDialog.SubagentInput{ w1, w2, w3 };
    var out: [CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput = undefined;
    try testing.expectEqual(@as(usize, 1), CleanupDialog.waiting_in(&all, "/proj/a", &out).len);
    try testing.expectEqual(@as(usize, 1), CleanupDialog.waiting_in(&all, "/proj/b", &out).len);
    try testing.expectEqual(@as(usize, 2), CleanupDialog.waiting_in(&all, "", &out).len);
}

// reference: src/gui/app_cleanup.odin:60
test "cleanup dialog: discard plan formats trees/artefacts and ignores stale gen" {
    var k: CleanupDialog = .{};
    k.open_subagent(.{ .id = "r1", .label = "Lane 1", .needs_you = true });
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
        k.open_subagent(.{ .id = "r1", .label = "Lane 1", .needs_you = true });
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
test "cleanup dialog: modal draws single subagent, confirm, selection, and size" {
    const gpa = testing.allocator;
    const Screen = struct {
        cleanup: CleanupDialog = .{},

        pub fn run(self: *@This(), ctx: *Context) titan.context.Error!void {
            try self.cleanup.draw(ctx);
        }
    };
    var screen: Screen = .{};
    const subagents = [_]CleanupDialog.SubagentInput{
        .{
            .id = "r1",
            .label = "Subagent A",
            .result = "dirty worktree",
            .project_dir = "/p",
            .needs_you = true,
            .dirty = true,
            .reclaimable_bytes = 2 * 1024 * 1024,
        },
        .{
            .id = "r2",
            .label = "Subagent B",
            .result = "unmerged branch",
            .project_dir = "/p",
            .needs_you = true,
            .unmerged = true,
            .reclaimable_bytes = 3 * 1024 * 1024,
        },
    };
    screen.cleanup.open_project(&subagents, "/p");
    try testing.expectEqual(@as(u64, 5 * 1024 * 1024), screen.cleanup.selected_reclaimable_bytes());

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Clean up subagents") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Subagent A") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Subagent B") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Reclaimable:") != null);

    // Toggle first item off -> reclaimable size drops to 3 MB.
    try t.click_tag(ctx, "wcu_run_select");
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(!screen.cleanup.runs[0].selected);
    try testing.expectEqual(@as(u64, 3 * 1024 * 1024), screen.cleanup.selected_reclaimable_bytes());

    // Single-subagent modal offers Discard changes... -> confirm stage -> Esc goes back.
    screen.cleanup.open_subagent(subagents[1]);
    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Cleanup waits for you") != null);
    try t.click_tag(ctx, "wcu_discard");
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(screen.cleanup.confirm);
    const plan_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.plan, plan_req.action);
    try testing.expectEqual(@as(u32, 1), plan_req.count);
    try testing.expectEqualStrings("r2", plan_req.id_at(0));

    // Back from discard confirm returns to main cleanup view without closing modal.
    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Discard its changes?") != null);
    try t.push(.{ .key = .{ .code = .escape } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(screen.cleanup.open);
    try testing.expect(!screen.cleanup.confirm);
}

// Per-subagent rows in the cleanup dialog: each waiting subagent has Keep files / Retry cleanup /
// Discard changes…, while Keep all / Retry all stay for the group.
test "cleanup dialog: per-subagent rows draw actions and keep group actions" {
    const gpa = testing.allocator;
    const Screen = struct {
        cleanup: CleanupDialog = .{},

        pub fn run(self: *@This(), ctx: *Context) titan.context.Error!void {
            try self.cleanup.draw(ctx);
        }
    };
    var screen: Screen = .{};
    const subagents = [_]CleanupDialog.SubagentInput{
        .{
            .id = "yr_3",
            .label = "subagent: Drop the cache",
            .result = "- /wt/yr-3 (branch b3) has uncommitted changes",
            .project_dir = "/p",
            .needs_you = true,
        },
        .{
            .id = "yr_1",
            .label = "subagent: Tune the parser",
            .result = "- /wt/yr-1 (branch b1) has uncommitted changes\n" ++
                "- and a second line of why",
            .project_dir = "/p",
            .needs_you = true,
        },
    };
    screen.cleanup.open_project(&subagents, "/p");

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const frame = t.recorded();
    try testing.expect(std.mem.indexOf(u8, frame, "subagent: Drop the cache") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "subagent: Tune the parser") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "and a second line of why") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Keep files") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Retry cleanup") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Discard changes…") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Keep all") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "Retry all") != null);

    // Clicking Keep files on row 1 sends keep for yr_1 only.
    try t.click_tag(ctx, "wcu_keep_1");
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    const keep_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.keep, keep_req.action);
    try testing.expectEqual(@as(u32, 1), keep_req.count);
    try testing.expectEqualStrings("yr_1", keep_req.id_at(0));

    // Reset busy state and click Retry cleanup on row 0 -> sends retry for yr_3 only.
    screen.cleanup.apply_result(keep_req.generation, &.{"yr_1"}, "");
    _ = screen.cleanup.tick();
    screen.cleanup.open_project(&subagents, "/p");
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "wcu_retry_0");
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    const retry_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.retry, retry_req.action);
    try testing.expectEqual(@as(u32, 1), retry_req.count);
    try testing.expectEqualStrings("yr_3", retry_req.id_at(0));
}

// Per-subagent Discard asks "Discard its changes?" and confirms discard for that subagent only.
test "cleanup dialog: per-subagent discard confirms and targets that subagent only" {
    const gpa = testing.allocator;
    const Screen = struct {
        cleanup: CleanupDialog = .{},

        pub fn run(self: *@This(), ctx: *Context) titan.context.Error!void {
            try self.cleanup.draw(ctx);
        }
    };
    var screen: Screen = .{};
    const subagents = [_]CleanupDialog.SubagentInput{
        .{
            .id = "yr_3",
            .label = "subagent: Drop the cache",
            .result = "- /wt/yr-3 has uncommitted changes",
            .project_dir = "/p",
            .needs_you = true,
        },
        .{
            .id = "yr_1",
            .label = "subagent: Tune the parser",
            .result = "- /wt/yr-1 has uncommitted changes",
            .project_dir = "/p",
            .needs_you = true,
        },
    };
    screen.cleanup.open_project(&subagents, "/p");

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "wcu_discard_1");
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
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
    try testing.expect(std.mem.indexOf(u8, confirm_frame, "subagent: Tune the parser") != null);
    try testing.expect(std.mem.indexOf(u8, confirm_frame, "subagent: Drop the cache") == null);

    try t.click_tag(ctx, "wcu_discard_btn");
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    const discard_req = screen.cleanup.take_request() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CleanupDialog.Action.discard, discard_req.action);
    try testing.expectEqual(@as(u32, 1), discard_req.count);
    try testing.expectEqualStrings("yr_1", discard_req.id_at(0));
}

test "cleanup dialog: pending subagents do not open cleanup while need-you row does" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    app.panels.sidebar_w = 480;
    try app.set_sessions(&.{
        .{ .id = "lll", .title = "split the cleanup", .status = .idle },
        .{ .id = "mmm", .title = "bring it back", .status = .idle },
    });
    try app.set_current("lll");
    const lll_subagents = [_]client.wire.SubagentInfo{
        .{ .session = "yr_3", .state = "done", .phase = "cleanup_waiting", .needs_you = true },
        .{ .session = "yr_2", .state = "done", .phase = "cleanup_waiting", .needs_you = true },
        .{ .session = "yr_1", .state = "done", .phase = "cleanup_waiting", .needs_you = true },
        .{ .session = "w_review", .name = "pending_review", .state = "done" },
        .{ .session = "w_reviewer", .name = "reviewer", .state = "sleeping", .of = "w_review" },
        .{ .session = "w_running", .name = "pending_running", .state = "running" },
        .{ .session = "w_child_p", .name = "pending_child", .state = "done" },
        .{
            .session = "w_child",
            .name = "child",
            .state = "queued",
            .parent_id = "w_child_p",
        },
        .{
            .session = "w_parent_c",
            .name = "pending_parent",
            .state = "done",
            .parent_id = "w_parent_a",
        },
        .{ .session = "w_parent_a", .name = "active_parent", .state = "sleeping" },
    };
    const mmm_subagents = [_]client.wire.SubagentInfo{
        .{
            .session = "w_bring",
            .name = "pending_bring",
            .state = "done",
            .phase = "cleanup_waiting",
            .needs_you = false,
        },
    };
    _ = app.load_subagents(&lll_subagents);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "3 need you") != null);

    // Clicking pending subagents must not open cleanup.
    for ([_][]const u8{
        "w_review",
        "w_child_p",
        "w_parent_c",
        "w_running",
    }) |name| {
        const idx = app.subagents.find(name) orelse return error.TestUnexpectedResult;
        app.open_subagent(@backingInt(idx));
        _ = try t.settle(ctx, &app);
        try testing.expect(!app.cleanup.open);
        try testing.expect(std.mem.find(u8, t.recorded(), "Keep files") == null);
        try t.press_key(.escape, .{});
        _ = try t.settle(ctx, &app);
    }

    // In the other session, pending_bring (cleanup_waiting, needs_you=false) stays closed.
    try app.set_current("mmm");
    _ = app.load_subagents(&mmm_subagents);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "pending_bring") != null);
    app.open_subagent(0);
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.cleanup.open);
    try testing.expect(std.mem.find(u8, t.recorded(), "Keep files") == null);

    // Back in lll, clicking the 3 need you count row opens the cleanup modal.
    try app.set_current("lll");
    _ = app.load_subagents(&lll_subagents);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "3 need you") != null);
    try t.click_tag(ctx, "subagent_need_you_0");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.cleanup.open);
    try testing.expect(std.mem.find(u8, t.recorded(), "Keep files") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Retry cleanup") != null);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.cleanup.open);
}

test "cleanup dialog: modal backdrop blocks hover, click-through, and right-click" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    app.panels.sidebar_w = 640;
    try app.set_sessions(&.{
        .{ .id = "lll", .title = "split the cleanup", .status = .idle },
    });
    try app.set_current("lll");
    _ = app.load_subagents(&.{
        .{
            .session = "yr_3",
            .state = "done",
            .phase = "cleanup_waiting",
            .needs_you = true,
            .held_by = "user",
            .held_reason = "- /wt/yr-3 (branch b3) has uncommitted changes",
        },
        .{
            .session = "yr_2",
            .state = "done",
            .phase = "cleanup_waiting",
            .needs_you = true,
            .held_by = "user",
            .held_reason = "- /nowhere/yr-2 has uncommitted changes",
        },
        .{
            .session = "yr_1",
            .state = "done",
            .phase = "cleanup_waiting",
            .needs_you = true,
            .held_by = "user",
            .held_reason = "- /nowhere/yr-1 has uncommitted changes\n- and a second line of why",
        },
    });
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "3 need you") != null);
    const need_pos = try titan.testing.Testing.center_of(ctx, "subagent_need_you_0");
    const sess_pos = try titan.testing.Testing.center_of(ctx, "session_0");

    // Open modal from count row; hovering behind backdrop must not draw the hover tooltip.
    try t.click(need_pos);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Keep files") != null);
    try t.push(.{ .motion = .{ .position = need_pos } });
    t.clock_ms += 900;
    _ = try t.settle(ctx, &app);
    const hint = "Click to keep, retry or discard its files";
    try testing.expect(std.mem.find(u8, t.recorded(), hint) == null);

    // Clicking the backdrop over the count row dismisses without re-opening the row beneath.
    try t.click(need_pos);
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.cleanup.open);
    try testing.expect(std.mem.find(u8, t.recorded(), "Keep files") == null);
    try testing.expect(std.mem.find(u8, t.recorded(), "3 need you") != null);

    // Re-open, verify multi-line reason, and right-clicking behind backdrop does not open menu.
    try t.click(need_pos);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Keep files") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "and a second line of why") != null);
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = sess_pos } });
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Clean up") == null);

    // Escape closes the modal and hovering the count row restores its tooltip.
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Keep files") == null);
    try t.push(.{ .motion = .{ .position = need_pos } });
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), hint) != null);
}
