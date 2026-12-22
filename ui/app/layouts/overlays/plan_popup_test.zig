const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../../app.zig");
const plan_view = @import("../../pages/plan/plan_view.zig");
const plan_popup = @import("plan_popup.zig");
const wire = ymir_client.wire;
const App = app_file.App;
const testing = std.testing;
const gpa = testing.allocator;

const TEST_LINE_H: plan_popup.LineHeights = .{ .ui = 16, .small = 16, .medium = 16 };

// no reference test: git grep plan_popup_step_tip a0301b53d -- src (only app_plan_popup.odin:136)
test "plan popup: the step hover card lists state, owner, skills, summary, brief and criteria" {
    const step: plan_popup.Step = .{
        .n = 2,
        .title = "Draw steps",
        .state = .blocked,
        .who = "w_1",
        .skills = &.{ "zig-lang", "ymir-ui" },
        .summary = "Half done.",
        .brief = "Draw each row.",
        .accept = &.{
            .{ .text = "open" },
            .{ .text = "passed", .checked = true, .pass = true },
            .{ .text = "failed", .checked = true },
        },
    };
    const tip = try plan_popup.step_tip(gpa, step);
    defer gpa.free(tip);
    try testing.expectEqualStrings("2. Draw steps\nblocked · w_1\nSkills: zig-lang, ymir-ui\n" ++
        "Half done.\nDraw each row.\n[ ] open\n[x] passed\n[!] failed", tip);
}

// no reference test: git grep plan_popup_step_tip a0301b53d -- src (only app_plan_popup.odin:136)
test "plan popup: a bare step hover card is its number, title and state" {
    const tip = try plan_popup.step_tip(gpa, .{ .n = 1, .title = "Read" });
    defer gpa.free(tip);
    try testing.expectEqualStrings("1. Read\ntodo", tip);
}

// no reference test: git grep plan_popup_skills a0301b53d -- src (only app_plan_popup.odin:130)
test "plan popup: the row skills suffix is empty without skills" {
    const none = try plan_popup.skills_text(gpa, .{ .n = 1, .title = "Read" });
    defer gpa.free(none);
    try testing.expectEqualStrings("", none);
    const step: plan_popup.Step = .{ .n = 1, .title = "Read", .skills = &.{ "a", "b" } };
    const some = try plan_popup.skills_text(gpa, step);
    defer gpa.free(some);
    try testing.expectEqualStrings(" · skills: a, b", some);
}

// reference: src/gui/app_plan_popup_test.odin:60
test "plan popup: pages walk newest first and fall back cleanly" {
    const history = [_]i64{ 5, 3, 2 };
    const assigned = [_]i64{ 4, 3 };
    var w: plan_popup.SubagentFacts = .{
        .id = "w",
        .own_plan = 5,
        .plan = 7,
        .plan_step = 1,
        .plan_history = &history,
        .assigned_plans = &assigned,
    };
    var ids = plan_popup.plan_popup_ids(&w);
    try testing.expectEqual(@as(usize, 5), ids.n);
    for ([_]i64{ 7, 5, 4, 3, 2 }, 0..) |want, i| {
        try testing.expectEqual(want, ids.v[i]);
    }
    try testing.expectEqual(@as(i64, 5), plan_popup.subagent_plan_selected(&w));
    w.plan_pick = 3;
    try testing.expectEqual(@as(i64, 3), plan_popup.subagent_plan_selected(&w));
    w.plan_pick = 99;
    try testing.expectEqual(@as(i64, 5), plan_popup.subagent_plan_selected(&w));
    w.plan_pick = plan_popup.PLAN_TASK_PICK;
    try testing.expectEqual(@as(i64, 5), plan_popup.subagent_plan_selected(&w));

    // No own plan: assigned plan opens; task page ends the list.
    w.own_plan = 0;
    w.plan_pick = 0;
    ids = plan_popup.plan_popup_ids(&w);
    try testing.expectEqual(@as(usize, 6), ids.n);
    try testing.expectEqual(@as(i64, 7), ids.v[0]);
    try testing.expectEqual(@as(i64, 0), ids.v[5]);
    try testing.expectEqual(@as(i64, 7), plan_popup.subagent_plan_selected(&w));
    w.plan_pick = plan_popup.PLAN_TASK_PICK;
    try testing.expectEqual(@as(i64, 0), plan_popup.subagent_plan_selected(&w));

    // Nothing assigned: task page opens first, followed by history.
    w.plan = 0;
    w.plan_step = 0;
    w.assigned_plans = &.{};
    ids = plan_popup.plan_popup_ids(&w);
    try testing.expectEqual(@as(usize, 4), ids.n);
    try testing.expectEqual(@as(i64, 0), ids.v[0]);
    try testing.expectEqual(@as(i64, 5), ids.v[1]);
    w.plan_pick = 0;
    try testing.expectEqual(@as(i64, 0), plan_popup.subagent_plan_selected(&w));
    w.plan_history = &.{};
    ids = plan_popup.plan_popup_ids(&w);
    try testing.expectEqual(@as(usize, 1), ids.n);
    try testing.expectEqual(@as(i64, 0), ids.v[0]);
}

// reference: src/gui/app_plan_popup_test.odin:130
test "plan popup: formatted text follows generation and reuses strings on resize" {
    var steps = [_]plan_popup.Step{
        .{ .n = 1, .title = "First", .state = .todo, .who = "owner" },
    };
    var p: plan_popup.Plan = .{ .id = 1, .title = "Short", .steps = &steps };
    var layout: plan_popup.PlanPopupLayout = .{};
    defer plan_popup.plan_popup_layout_destroy(gpa, &layout);

    try plan_popup.plan_popup_measure(gpa, &layout, null, p, .{
        .width = 200,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
    });
    try testing.expectEqualStrings("plan.1", layout.popup_id);
    try testing.expectEqualStrings("Short", layout.title);
    try testing.expectEqualStrings("P1 · open · 0/1", layout.meta);
    try testing.expectEqualStrings("- First", layout.rows.items[0].title);
    try testing.expect(std.mem.find(u8, layout.rows.items[0].meta, "1. First\ntodo · owner") !=
        null);

    const title_ptr = layout.title.ptr;
    const step_ptr = layout.rows.items[0].title.ptr;
    const meta_ptr = layout.rows.items[0].meta.ptr;
    const id_ptr = layout.popup_id.ptr;

    // Geometry-only invalidation reuses owned formatted strings at same generation.
    p.summary = "A changed plan description long enough to wrap over several popup lines, " ++
        "again and again";
    try plan_popup.plan_popup_measure(gpa, &layout, null, p, .{
        .width = 201,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
    });
    try testing.expectEqual(@as(f32, 0), layout.summary_h);
    try testing.expectEqual(title_ptr, layout.title.ptr);
    try testing.expectEqual(step_ptr, layout.rows.items[0].title.ptr);
    try testing.expectEqual(meta_ptr, layout.rows.items[0].meta.ptr);
    try testing.expectEqual(id_ptr, layout.popup_id.ptr);

    // New generation refreshes formatted text and summary wrapping.
    steps[0].title = "Updated";
    steps[0].state = .done;
    steps[0].who = "";
    try plan_popup.plan_popup_measure(gpa, &layout, null, p, .{
        .width = 201,
        .scale = 1,
        .generation = 2,
        .line_h = TEST_LINE_H,
    });
    try testing.expect(layout.summary_h > 16);
    try testing.expectEqualStrings("- Updated", layout.rows.items[0].title);
    try testing.expectEqualStrings("P1 · open · 1/1", layout.meta);

    p.id = 2;
    p.steps = &.{};
    try plan_popup.plan_popup_measure(gpa, &layout, null, p, .{
        .width = 201,
        .scale = 1,
        .generation = 2,
        .line_h = TEST_LINE_H,
    });
    try testing.expectEqualStrings("plan.2", layout.popup_id);
    try testing.expectEqual(@as(usize, 0), layout.rows.items.len);

    plan_popup.plan_popup_layout_destroy(gpa, &layout);
    try testing.expect(!layout.valid);
    try testing.expectEqualStrings("", layout.title);
    try testing.expectEqualStrings("", layout.popup_id);
    try testing.expectEqual(@as(usize, 0), layout.rows.items.len);
    try testing.expectEqual(@as(usize, 0), layout.lines.items.len);
}

// reference: src/gui/app_plan_popup_test.odin:165
test "plan popup: measures rows, active y, width invalidation, and task page" {
    const steps = [_]plan_popup.Step{
        .{
            .n = 1,
            .title = "A long step title that stays on one line however narrow the popup is",
            .brief = "A detailed brief that shows in the hover card only.",
            .state = .done,
        },
        .{ .n = 2, .title = "Following step", .state = .active },
        .{ .n = 3, .title = "Last", .who = "me" },
    };
    const p: plan_popup.Plan = .{
        .id = 1,
        .title = "Measured plan",
        .summary = "Plan description that wraps over more than one line in a narrow popup",
        .steps = &steps,
    };
    var layout: plan_popup.PlanPopupLayout = .{};
    defer plan_popup.plan_popup_layout_destroy(gpa, &layout);
    const w: plan_popup.SubagentFacts = .{ .id = "me", .own_plan = 1 };

    try plan_popup.plan_popup_measure(gpa, &layout, null, p, .{
        .width = 100,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
        .subagent = &w,
    });
    try testing.expect(layout.summary_h > 16);
    const pitch = plan_popup.plan_popup_pitch(16, 1);
    try testing.expectEqual(layout.summary_h + 8, layout.rows.items[0].y);
    try testing.expectEqual(layout.rows.items[0].y + pitch, layout.rows.items[1].y);
    try testing.expectEqual(layout.rows.items[2].y + pitch, layout.height);
    try testing.expectEqual(layout.rows.items[1].y, layout.active_y);
    try testing.expect(std.mem.find(u8, layout.rows.items[0].meta, "A detailed brief") != null);
    try testing.expect(!layout.rows.items[0].assigned);
    try testing.expect(!layout.rows.items[1].assigned);
    try testing.expect(layout.rows.items[2].assigned);

    const h = layout.height;
    try plan_popup.plan_popup_measure(gpa, &layout, null, p, .{
        .width = 800,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
        .subagent = &w,
    });
    try testing.expect(layout.height < h);

    // Subagent with no plan: title, run status, task brief, and last report fill the page.
    const w2: plan_popup.SubagentFacts = .{
        .id = "idle",
        .display_title = "Investigate cleanup",
        .brief = "Find why worktrees remain.",
        .result = "Removed 2 stale worktrees.",
        .status = "Running",
        .plans_ready = true,
    };
    try plan_popup.plan_popup_measure(gpa, &layout, null, .{}, .{
        .width = 300,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
        .subagent = &w2,
    });
    try testing.expectEqualStrings("Investigate cleanup", layout.title);
    try testing.expectEqualStrings("Running", layout.meta);
    try testing.expectEqualStrings(
        "Task: Find why worktrees remain.\n\nLast report: Removed 2 stale worktrees.",
        layout.summary,
    );
    try testing.expect(std.mem.find(u8, layout.summary, "No plan: it works from") == null);
    try testing.expectEqual(@as(usize, 0), layout.rows.items.len);
}

// reference: src/gui/app_plan_popup_test.odin:198
test "plan popup: close rect keeps nav and close apart across scales" {
    const scales = [_]f32{ 0.75, 1, 1.5, 2 };
    for (scales) |s| {
        const pop: titan.metrics.Rect = .{
            .x = 100 * s,
            .y = 200 * s,
            .width = plan_popup.PLAN_POP_W * s,
            .height = plan_popup.PLAN_POP_H * s,
        };
        const nav = plan_popup.PLAN_NAV * s;
        const next: titan.metrics.Rect = .{
            .x = pop.x + pop.width - 12 * s - nav,
            .y = pop.y + 12 * s,
            .width = nav,
            .height = nav,
        };
        const close = plan_popup.plan_popup_close_rect(pop, s);
        try testing.expect(next.y + next.height <= close.y);
        try testing.expect(close.x >= next.x);
        try testing.expect(close.x + close.width <= next.x + next.width);
        try testing.expect(close.y + close.height <= plan_popup.plan_popup_body_top(s) + pop.y);
    }
}

// reference: src/gui/app_plan_popup_test.odin:97
test "plan popup: close releases layout ownership and reopen rebuilds" {
    var ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 500 }, 1));
    defer renderer.deinit();

    var state: plan_popup.PopupState = .{};
    defer state.deinit(gpa);
    const p: plan_popup.Plan = .{ .id = 1, .title = "Owned popup" };
    var w: plan_popup.SubagentFacts = .{ .id = "w1", .plan = 1, .plan_popup = true };

    try plan_popup.plan_popup_measure(gpa, &state.layout, null, p, .{
        .width = 200,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
    });
    // Escape closes the popup and destroys layout.
    try renderer.press_key(.escape, .{});
    const EscapeStep = struct {
        state: *plan_popup.PopupState,
        w: *plan_popup.SubagentFacts,
        outcome: plan_popup.PopupOutcome = .{},
        pub fn run(self: *@This(), c: *titan.Context) plan_popup.DrawError!void {
            self.outcome = try plan_popup.subagent_plan_popup(
                gpa,
                self.state,
                c,
                .{ .x = 10, .y = 10, .width = 100, .height = 24 },
                self.w,
                true,
            );
        }
    };
    var step: EscapeStep = .{ .state = &state, .w = &w };
    _ = try titan.renderer.run_frame(ctx, &renderer, &step);
    try testing.expect(step.outcome.closed);
    try testing.expect(!state.layout.valid);
    try testing.expectEqualStrings("", state.layout.title);
    try testing.expectEqualStrings("", state.layout.popup_id);
    try testing.expectEqual(@as(usize, 0), state.layout.rows.items.len);
    try testing.expectEqual(@as(usize, 0), state.layout.lines.items.len);

    // Reopen rebuilds even at the same generation.
    try plan_popup.plan_popup_measure(gpa, &state.layout, null, p, .{
        .width = 200,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
    });
    try testing.expectEqualStrings("Owned popup", state.layout.title);
    try testing.expectEqualStrings("P1 · open · 0/0", state.layout.meta);
    try testing.expect(state.layout.valid);

    // Footer-toggle close (plan_popup = false) releases storage.
    w.plan_popup = false;
    _ = try titan.renderer.run_frame(ctx, &renderer, &step);
    try testing.expect(!state.layout.valid);
    try testing.expectEqualStrings("", state.layout.title);

    // Absent subagent (navigation) releases storage.
    try plan_popup.plan_popup_measure(gpa, &state.layout, null, p, .{
        .width = 200,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
    });
    const NilStep = struct {
        state: *plan_popup.PopupState,
        pub fn run(self: *@This(), c: *titan.Context) plan_popup.DrawError!void {
            _ = try plan_popup.subagent_plan_popup(
                gpa,
                self.state,
                c,
                .{ .x = 10, .y = 10, .width = 100, .height = 24 },
                null,
                true,
            );
        }
    };
    var nil_step: NilStep = .{ .state = &state };
    _ = try titan.renderer.run_frame(ctx, &renderer, &nil_step);
    try testing.expect(!state.layout.valid);

    // Zero-width anchor releases storage.
    try plan_popup.plan_popup_measure(gpa, &state.layout, null, p, .{
        .width = 200,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
    });
    w.plan_popup = true;
    const ZeroStep = struct {
        state: *plan_popup.PopupState,
        w: *const plan_popup.SubagentFacts,
        pub fn run(self: *@This(), c: *titan.Context) plan_popup.DrawError!void {
            _ = try plan_popup.subagent_plan_popup(gpa, self.state, c, .{}, self.w, true);
        }
    };
    var zero_step: ZeroStep = .{ .state = &state, .w = &w };
    _ = try titan.renderer.run_frame(ctx, &renderer, &zero_step);
    try testing.expect(!state.layout.valid);
}

// reference: src/gui/app_plan_popup_test.odin:13
test "plan popup: missing page stays idle without redraw loop and closes on Escape" {
    var ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 500 }, 1));
    defer renderer.deinit();

    var plans: plan_view.PlanView = .{};
    defer plans.deinit(gpa);
    var state: plan_popup.PopupState = .{};
    defer state.deinit(gpa);
    const history = [_]i64{ 10, 9 };
    var w: plan_popup.SubagentFacts = .{
        .id = "missing-page",
        .own_plan = 10,
        .plan_pick = 9,
        .plan_history = &history,
        .plan_popup = true,
        .plans_ready = true,
    };
    const keep: titan.metrics.Rect = .{ .x = 10, .y = 10, .width = 40, .height = 24 };
    const tl: titan.metrics.Rect = .{ .x = 0, .y = 0, .width = 600, .height = 500 };

    const RunStep = struct {
        state: *plan_popup.PopupState,
        plans: *const plan_view.PlanView,
        w: *plan_popup.SubagentFacts,
        keep: titan.metrics.Rect,
        tl: titan.metrics.Rect,
        outcome: plan_popup.PopupOutcome = .{},
        pub fn run(self: *@This(), c: *titan.Context) plan_popup.DrawError!void {
            self.state.frame = try plan_popup.plan_popup_geometry(
                gpa,
                self.state,
                self.plans,
                c,
                self.keep,
                self.tl,
                self.w,
                1,
                0,
                TEST_LINE_H,
            );
            self.outcome = try plan_popup.subagent_plan_popup(
                gpa,
                self.state,
                c,
                self.keep,
                self.w,
                true,
            );
        }
    };
    var runner: RunStep = .{
        .state = &state,
        .plans = &plans,
        .w = &w,
        .keep = keep,
        .tl = tl,
    };
    for (0..4) |_| {
        _ = try titan.renderer.run_frame(ctx, &renderer, &runner);
        try testing.expectEqual(@as(i64, 9), state.frame.id);
        try testing.expect(!runner.outcome.redo_frame);
        try testing.expect(!runner.outcome.closed);
        try testing.expectEqual(@as(?i64, null), runner.outcome.new_pick);
        try testing.expect(state.layout.loading);
        try testing.expect(std.mem.find(u8, state.layout.summary, "Loading") != null);
    }

    try renderer.press_key(.escape, .{});
    _ = try titan.renderer.run_frame(ctx, &renderer, &runner);
    try testing.expect(runner.outcome.closed);
    try testing.expect(runner.outcome.redo_frame);
    try testing.expect(!state.layout.valid);
}

// reference: src/gui/app_assigned_plan_test.odin:11
test "plan popup: assigned parent plan hides sibling steps and tracks availability" {
    var layout: plan_popup.PlanPopupLayout = .{};
    defer plan_popup.plan_popup_layout_destroy(gpa, &layout);

    const steps = [_]plan_popup.Step{
        .{
            .n = 1,
            .title = "Repair the parser",
            .who = "subagent",
            .summary = "Keep saved entries intact.",
        },
        .{ .n = 2, .title = "Sibling task", .who = "sibling" },
    };
    const parent_plan: plan_popup.Plan = .{
        .id = 1,
        .title = "Parent delivery",
        .summary = "Shared scope",
        .steps = &steps,
    };
    const assigned = [_]i64{1};
    var w: plan_popup.SubagentFacts = .{
        .id = "subagent",
        .display_title = "Repair saved entries",
        .plan = 1,
        .plan_step = 1,
        .assigned_plans = &assigned,
        .plans_ready = true,
    };

    try plan_popup.plan_popup_measure(gpa, &layout, null, parent_plan, .{
        .width = 400,
        .scale = 1,
        .generation = 1,
        .line_h = TEST_LINE_H,
        .subagent = &w,
    });
    try testing.expectEqualStrings("Parent delivery", layout.title);
    try testing.expectEqual(@as(usize, 1), layout.rows.items.len);
    try testing.expect(std.mem.find(u8, layout.rows.items[0].title, "Repair the parser") != null);
    try testing.expect(std.mem.find(u8, layout.rows.items[0].meta, "Keep saved entries intact.") !=
        null);
    try testing.expect(layout.rows.items[0].assigned);
    try testing.expectEqualStrings("", layout.summary);

    // Unavailable planner shows unavailable summary when page is missing.
    w.plans_ready = false;
    try plan_popup.plan_popup_measure(gpa, &layout, null, .{ .id = 1 }, .{
        .width = 400,
        .scale = 1,
        .generation = 2,
        .line_h = TEST_LINE_H,
        .subagent = &w,
        .loading = true,
    });
    try testing.expect(layout.loading);
    try testing.expect(std.mem.find(u8, layout.summary, "unavailable") != null);
}

// reference: src/gui/app_assigned_plan_test.odin:71
test "plan popup: distinguishes unknown planner from confirmed task-only absence" {
    var layout: plan_popup.PlanPopupLayout = .{};
    defer plan_popup.plan_popup_layout_destroy(gpa, &layout);

    var w: plan_popup.SubagentFacts = .{
        .id = "untracked",
        .display_title = "Investigate subagent cleanup",
        .display_description = "Find why completed worktrees remain.",
        .plans_ready = false,
    };
    try plan_popup.plan_popup_measure(gpa, &layout, null, .{}, .{
        .width = 300,
        .scale = 1,
        .generation = 0,
        .line_h = TEST_LINE_H,
        .subagent = &w,
    });
    try testing.expect(std.mem.find(u8, layout.summary, "unavailable") != null);

    w.plans_ready = true;
    try plan_popup.plan_popup_measure(gpa, &layout, null, .{}, .{
        .width = 300,
        .scale = 1,
        .generation = 0,
        .line_h = TEST_LINE_H,
        .subagent = &w,
    });
    try testing.expect(std.mem.find(u8, layout.summary, "No plan: it works from") == null);
    try testing.expect(std.mem.find(u8, layout.summary, "unavailable") == null);
    try testing.expectEqualStrings(w.display_description, layout.summary);
    try testing.expectEqualStrings(w.display_title, layout.title);
}

// reference: src/gui/app_assigned_plan_test.odin:89
test "plan popup: cache removal bumps generation and clears stale step detail" {
    var plans: plan_view.PlanView = .{};
    defer plans.deinit(gpa);
    var layout: plan_popup.PlanPopupLayout = .{};
    defer plan_popup.plan_popup_layout_destroy(gpa, &layout);

    const steps = [_]plan_popup.Step{
        .{ .n = 1, .title = "Assigned task", .who = "subagent" },
    };
    _ = try plans.poll_apply(gpa, "/project", null, .{
        .cwd = "/project",
        .wanted = &.{7},
        .updates = &.{.{
            .plan = .{ .id = 7, .title = "Parent", .steps = &steps },
            .stamp = 1,
        }},
    });
    const w: plan_popup.SubagentFacts = .{
        .id = "subagent",
        .plan = 7,
        .plan_step = 1,
        .plans_ready = true,
    };
    try plan_popup.plan_popup_measure(gpa, &layout, null, plans.cached(7).?, .{
        .width = 300,
        .scale = 1,
        .generation = plans.generation,
        .line_h = TEST_LINE_H,
        .subagent = &w,
    });
    try testing.expectEqual(@as(usize, 1), layout.rows.items.len);

    const before = plans.generation;
    _ = try plans.poll_apply(gpa, "/project", null, .{
        .cwd = "/project",
        .wanted = &.{},
        .updates = &.{},
    });
    try testing.expect(plans.generation > before);
    try testing.expect(plans.cached(7) == null);

    try plan_popup.plan_popup_measure(gpa, &layout, null, .{ .id = 7 }, .{
        .width = 300,
        .scale = 1,
        .generation = plans.generation,
        .line_h = TEST_LINE_H,
        .subagent = &w,
        .loading = true,
    });
    try testing.expectEqual(@as(usize, 0), layout.rows.items.len);
}

// no reference test: git grep subagent_planner a0301b53d -- src (only app_layout.odin)
test "plan popup: subagent bar button opens popup, navigates pages, and closes cleanly" {
    var app: App = .init(gpa);
    defer app.deinit();
    var ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 600 }, 1));
    defer renderer.deinit();

    app.set_project_root("/project");
    try app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try app.set_current("s_1");
    _ = app.load_subagents(&.{.{
        .session = "yw_1",
        .state = "running",
        .plan = 7,
        .step = 1,
    }});
    app.open_subagent(0);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const steps7 = [_]wire.PlanStep{
        .{ .step = 1, .title = "Subagent step", .state = .active, .subagent = "yw_1" },
        .{ .step = 2, .title = "Other step", .state = .todo, .subagent = "yw_2" },
    };
    const wire_plans = [_]wire.Plan{
        .{ .id = 7, .title = "Shared Plan", .state = .open, .steps = &steps7 },
    };
    _ = try app.plan.apply_wire(
        gpa,
        arena_state.allocator(),
        "/project",
        app.current(),
        .{ .plans = &wire_plans },
    );

    _ = try renderer.settle(ctx, &app);
    _ = app.take_intent();
    try testing.expect(ctx.find_tag("subagent_planner") != null);
    try testing.expect(ctx.find_tag("subagent_plan_popup") == null);

    // Click "Plan" button in subagent bar: opens popup and asks for read_plan.
    try renderer.click_tag(ctx, "subagent_planner");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(app.subagents.plan_popups[0]);
    try testing.expectEqual(app_file.Intent.read_plan, app.take_intent());
    try testing.expect(ctx.find_tag("subagent_plan_popup") != null);
    try testing.expect(ctx.find_tag("plan_popup_prev") != null);
    try testing.expect(ctx.find_tag("plan_popup_next") != null);
    try testing.expect(ctx.find_tag("subagent_plan_close") != null);
    try testing.expectEqual(@as(usize, 1), app.plan_popup.layout.rows.items.len);

    // Click Previous navigates from assigned plan P7 to Task page (PLAN_TASK_PICK).
    try renderer.click_tag(ctx, "plan_popup_prev");
    _ = try renderer.settle(ctx, &app);
    try testing.expectEqual(plan_popup.PLAN_TASK_PICK, app.subagents.plan_picks[0]);

    // Click Close closes popup and destroys layout.
    try renderer.click_tag(ctx, "subagent_plan_close");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(!app.subagents.plan_popups[0]);
    try testing.expect(!app.plan_popup.layout.valid);
    try testing.expect(ctx.find_tag("subagent_plan_popup") == null);
}

test "plan popup: subagent without plan shows task brief and last report without nav arrows" {
    var app: App = .init(gpa);
    defer app.deinit();
    var ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(
        gpa,
        .pixels(.{ .width = 1400, .height = 600 }, 1),
    );
    defer renderer.deinit();

    app.set_project_root("/project");
    try app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try app.set_current("s_1");
    _ = app.load_subagents(&.{.{
        .session = "yw_task",
        .state = "done",
        .task = "Audit sidebar hover cards",
        .result = "Removed placeholder text and checked both scales.",
    }});
    app.open_subagent(0);
    app.plan.plans_ready = true;

    _ = try renderer.settle(ctx, &app);
    try renderer.click_tag(ctx, "subagent_planner");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(ctx.find_tag("subagent_plan_popup") != null);
    try testing.expect(ctx.find_tag("plan_popup_prev") == null);
    try testing.expect(ctx.find_tag("plan_popup_next") == null);
    try testing.expect(ctx.find_tag("subagent_plan_close") != null);
    try testing.expect(std.mem.find(
        u8,
        app.plan_popup.layout.summary,
        "Task: Audit sidebar hover cards",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        app.plan_popup.layout.summary,
        "Last report: Removed placeholder text and checked both scales.",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        app.plan_popup.layout.summary,
        "No plan: it works from",
    ) == null);
}

test "plan popup: subagent without plan or task brief does not open empty panel" {
    var app: App = .init(gpa);
    defer app.deinit();
    var ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(
        gpa,
        .pixels(.{ .width = 1400, .height = 600 }, 1),
    );
    defer renderer.deinit();

    app.set_project_root("/project");
    try app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try app.set_current("s_1");
    _ = app.load_subagents(&.{.{
        .session = "yw_empty",
        .state = "running",
    }});
    app.open_subagent(0);
    app.plan.plans_ready = true;

    _ = try renderer.settle(ctx, &app);
    try renderer.click_tag(ctx, "subagent_planner");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(!app.subagents.plan_popups[0]);
    try testing.expect(ctx.find_tag("subagent_plan_popup") == null);
}
