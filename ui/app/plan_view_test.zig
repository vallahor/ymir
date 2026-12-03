const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const diff_view = @import("diff_view.zig");
const plan_view = @import("plan_view.zig");
const wire = ymir_client.wire;
const App = app_file.App;
const testing = std.testing;
const gpa = testing.allocator;

const Screen = struct {
    app: App,
    ctx: *ymui.Context,
    renderer: ymui.testing.Testing,

    fn init(s: *Screen) !void {
        s.app = .init(gpa);
        errdefer s.app.deinit();
        s.ctx = try ymui.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        s.renderer = .init(gpa, .pixels(.{ .width = 1400, .height = 600 }, 1));
        errdefer s.renderer.deinit();
        s.app.set_project_root("/project");
        try s.app.set_sessions(&.{.{
            .id = "s_1",
            .title = "Main session",
            .status = .idle,
        }});
        try s.app.set_current("s_1");
        try s.draw();
    }

    fn deinit(s: *Screen) void {
        s.renderer.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn draw(s: *Screen) !void {
        _ = try s.renderer.settle(s.ctx, &s.app);
    }

    fn click_tag(s: *Screen, tag: []const u8) !void {
        try s.renderer.click_tag(s.ctx, tag);
        try s.draw();
    }

    fn key(s: *Screen, code: ymui.event.KeyCode) !void {
        try s.renderer.press_key(code, .{});
        try s.draw();
    }

    fn char_key(s: *Screen, ch: u21) !void {
        try s.renderer.type_char(ch);
        try s.draw();
    }
};

// no reference test: git grep step_icon a0301b53d -- src (only app_plan.odin:149)
test "plan view: step_icon maps every step state to its icon and color" {
    const todo = plan_view.step_icon(.todo);
    try testing.expectEqual(ymui.command.Icon.circle, todo.icon);
    try testing.expectEqual(ymui.command.ColorToken.muted, todo.color);

    const active = plan_view.step_icon(.active);
    try testing.expectEqual(ymui.command.Icon.circle_dot, active.icon);
    try testing.expectEqual(ymui.command.ColorToken.accent, active.color);

    const done = plan_view.step_icon(.done);
    try testing.expectEqual(ymui.command.Icon.circle_check, done.icon);
    try testing.expectEqual(ymui.command.ColorToken.success, done.color);

    const skipped = plan_view.step_icon(.skipped);
    try testing.expectEqual(ymui.command.Icon.circle, skipped.icon);
    try testing.expectEqual(ymui.command.ColorToken.faint_text, skipped.color);

    const blocked = plan_view.step_icon(.blocked);
    try testing.expectEqual(ymui.command.Icon.circle_alert, blocked.icon);
    try testing.expectEqual(ymui.command.ColorToken.warning, blocked.color);
}

// no reference test: git grep plan_command a0301b53d -- src (only app_plan.odin:304)
test "plan view: parse_command accepts /plan and /planner forms and rejects invalid input" {
    try testing.expectEqual(@as(?i64, 0), plan_view.parse_command("/plan"));
    try testing.expectEqual(@as(?i64, 0), plan_view.parse_command("  /plan  \n"));
    try testing.expectEqual(@as(?i64, 0), plan_view.parse_command("/planner"));
    try testing.expectEqual(@as(?i64, 3), plan_view.parse_command("/plan 3"));
    try testing.expectEqual(@as(?i64, 3), plan_view.parse_command("/plan P3"));
    try testing.expectEqual(@as(?i64, 12), plan_view.parse_command("/plan p12"));
    try testing.expectEqual(@as(?i64, 5), plan_view.parse_command("/planner P5"));

    try testing.expectEqual(@as(?i64, null), plan_view.parse_command("plan"));
    try testing.expectEqual(@as(?i64, null), plan_view.parse_command("/plans"));
    try testing.expectEqual(@as(?i64, null), plan_view.parse_command("/plannerx"));
    try testing.expectEqual(@as(?i64, null), plan_view.parse_command("/plan P"));
    try testing.expectEqual(@as(?i64, null), plan_view.parse_command("/plan 0"));
    try testing.expectEqual(@as(?i64, null), plan_view.parse_command("/plan -4"));
    try testing.expectEqual(@as(?i64, null), plan_view.parse_command("/plan abc"));
}

// no reference test: git grep plan_poll_apply a0301b53d -- src (only app_plan.odin:43)
test "plan view: cache tracks generations, stamps, evictions, and ignores stale cwd" {
    var view: plan_view.PlanView = .{};
    defer view.deinit(gpa);

    try view.request_read(gpa, "/project", false);
    try testing.expect(view.take_read());
    try testing.expect(!view.take_read());

    const steps_v1 = [_]plan_view.Step{
        .{ .n = 1, .title = "Read code", .state = .done, .who = "w1" },
        .{ .n = 2, .title = "Write tests", .state = .active, .who = "w2" },
    };
    const p1: plan_view.Plan = .{
        .id = 4,
        .cwd = "/project",
        .title = "Implement plans",
        .summary = "Build GUI plan view",
        .state = .open,
        .steps = &steps_v1,
    };
    const out1 = try view.poll_apply(gpa, "/project", "s_1", .{
        .cwd = "/project",
        .selected = 4,
        .others = &.{2},
        .wanted = &.{4},
        .updates = &.{.{ .plan = p1, .stamp = 101 }},
    });
    try testing.expect(out1.changed);
    try testing.expectEqual(@as(i64, 4), view.shown);
    try testing.expectEqual(@as(u64, 1), view.cache_generation(4));
    try testing.expectEqual(@as(u64, 0), view.cache_generation(99));

    const cached = view.cached(4).?;
    try testing.expectEqualStrings("Implement plans", cached.title);
    try testing.expectEqual(@as(usize, 2), cached.steps.len);

    const stamps = try view.cache_stamps(gpa);
    defer gpa.free(stamps);
    try testing.expectEqual(@as(usize, 1), stamps.len);
    try testing.expectEqual(@as(i64, 4), stamps[0].id);
    try testing.expectEqual(@as(u64, 101), stamps[0].stamp);

    // Stale cwd poll does not replace the active project's shown plan or others list.
    _ = try view.poll_apply(gpa, "/project", "s_1", .{
        .cwd = "/other",
        .selected = 9,
        .others = &.{99},
        .wanted = &.{ 4, 9 },
        .updates = &.{.{ .plan = .{ .id = 9, .title = "Other project" }, .stamp = 9 }},
    });
    try testing.expectEqual(@as(i64, 4), view.shown);
    try testing.expectEqual(@as(usize, 1), view.others.items.len);
    try testing.expectEqual(@as(i64, 2), view.others.items[0]);

    // Eviction bumps generation and removes absent plan.
    const gen_before = view.generation;
    const out2 = try view.poll_apply(gpa, "/project", "s_1", .{
        .cwd = "/project",
        .selected = 0,
        .wanted = &.{},
        .updates = &.{},
    });
    try testing.expect(out2.changed);
    try testing.expect(view.generation > gen_before);
    try testing.expect(view.cached(4) == null);
    try testing.expectEqual(@as(i64, 0), view.shown);
}

// no reference test: git grep plan_export a0301b53d -- src (only app_plan.odin:213)
test "plan view: markdown formats plan details and export_markdown writes file" {
    const accept = [_]plan_view.Criterion{
        .{ .n = 1, .text = "Compiles", .checked = true, .pass = true },
        .{ .n = 2, .text = "No leaks", .checked = true, .pass = false, .note = "check gpa" },
        .{ .n = 3, .text = "Reviewed" },
    };
    const steps = [_]plan_view.Step{
        .{
            .n = 1,
            .title = "Parse wire",
            .state = .done,
            .who = "worker_a",
            .summary = "Decoded plan/read.",
        },
        .{
            .n = 2,
            .title = "Render view",
            .state = .blocked,
            .needs = &.{1},
            .uses = &.{1},
            .brief = "Wire into add-view menu.",
            .notes = "Waiting on review.",
            .accept = &accept,
        },
    };
    const p: plan_view.Plan = .{
        .id = 7,
        .cwd = "/project",
        .title = "GUI Plan Parity",
        .summary = "Close remaining GUI plan rows.",
        .state = .open,
        .steps = &steps,
    };

    const md = try plan_view.markdown(gpa, p);
    defer gpa.free(md);
    const expected =
        \\# P7 · GUI Plan Parity
        \\
        \\open · 1/2 done · /project · updated 1970-01-01 00:00 UTC
        \\
        \\Close remaining GUI plan rows.
        \\
        \\- [x] **1. Parse wire** · worker_a
        \\  Decoded plan/read.
        \\- [ ] **2. Render view** _(blocked)_ · needs 1 · uses 1 (ask worker_a)
        \\  - [x] 1. Compiles
        \\  - [!] 2. No leaks — check gpa
        \\  - [ ] 3. Reviewed
        \\
        \\  Notes:
        \\
        \\Waiting on review.
        \\  > Wire into add-view menu.
        \\
    ;
    try testing.expectEqualStrings(expected, md);

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);

    const saved = (try plan_view.export_markdown(gpa, io, p, null, dir_path, true)).?;
    defer gpa.free(saved);
    try testing.expect(std.mem.endsWith(u8, saved, "/ymir-plan-P7.md"));

    const written = try tmp.dir.readFileAlloc(io, "ymir-plan-P7.md", gpa, .limited(64 * 1024));
    defer gpa.free(written);
    try testing.expectEqualStrings(expected, written);
}

// no reference test: git grep plan_local_action a0301b53d -- src (only app_plan.odin:320)
test "plan view: /plan intercepts composer submit locally and appends expanded row or toast" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();

    // Type "/plan " and press Enter: intercepts locally as .read_plan, not .submit.
    s.app.palette.loaded = true;
    s.app.focus = .composer;
    try s.renderer.write_text("/plan ");
    try s.draw();
    _ = s.app.take_intent();
    try s.key(.enter);
    try testing.expectEqual(app_file.Intent.read_plan, s.app.take_intent());
    try testing.expect(s.app.plan.chat_pending);
    try testing.expectEqual(@as(i64, 0), s.app.plan.chat_id);
    try testing.expectEqual(@as(u32, 0), s.app.timeline.row_count());

    // Apply wire result with an open plan: appends expanded custom row and clears composer.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const wire_steps = [_]wire.PlanStep{
        .{ .step = 1, .title = "Ship plan view", .state = .done, .worker = "w1" },
    };
    const wire_plans = [_]wire.Plan{
        .{ .id = 3, .title = "Delivery", .state = .open, .steps = &wire_steps },
    };
    const outcome = try s.app.plan.apply_wire(
        gpa,
        arena_state.allocator(),
        "/project",
        s.app.current(),
        .{ .plans = &wire_plans },
    );
    try s.app.apply_plan_outcome(outcome);
    try testing.expectEqual(@as(u32, 1), s.app.timeline.row_count());
    try testing.expectEqualStrings("", s.app.composer.text());
    const row = s.app.timeline.row(0);
    try testing.expectEqual(wire.ItemKind.@"x-ymir/custom", row.kind);
    try testing.expectEqualStrings("Plan P3 · Delivery", row.title);
    try testing.expect(std.mem.find(u8, row.body, "# P3 · Delivery") != null);
    try testing.expect(s.app.view.open.isSet(0));
    try s.draw();

    // Missing specific plan ID shows "No plan P99" toast.
    try s.renderer.write_text("/plan 99");
    try s.draw();
    try s.key(.enter);
    try testing.expectEqual(app_file.Intent.read_plan, s.app.take_intent());
    const miss = try s.app.plan.apply_wire(
        gpa,
        arena_state.allocator(),
        "/project",
        s.app.current(),
        .{ .plans = &wire_plans },
    );
    try s.app.apply_plan_outcome(miss);
    try testing.expectEqual(@as(u32, 1), s.app.toasts.count);
    try testing.expectEqualStrings("No plan P99", s.app.toasts.items()[0].text());

    // No open plan shows exact EN message.
    s.app.composer.sent();
    try s.renderer.write_text("/plan ");
    try s.draw();
    _ = s.app.take_intent();
    try s.key(.enter);
    _ = s.app.take_intent();
    const empty_out = try s.app.plan.apply_wire(
        gpa,
        arena_state.allocator(),
        "/project",
        s.app.current(),
        .{ .plans = &.{} },
    );
    try s.app.apply_plan_outcome(empty_out);
    try testing.expectEqualStrings(
        plan_view.TEXT_NO_OPEN,
        s.app.toasts.items()[s.app.toasts.count - 1].text(),
    );
}

// no reference test: git grep plan_draw a0301b53d -- src (only app_plan.odin:222)
test "plan view: opens from add-view menu, renders empty and populated states, copies and exports" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();

    // Open Plan view via '+' launcher menu -> view_plan (per zig-gui-tabs decision).
    try s.click_tag("center_plus");
    try testing.expect(s.ctx.find_tag("view_plan") != null);
    try s.click_tag("view_plan");
    try testing.expect(s.app.dock.contains(.plan));
    try testing.expectEqual(.plan, s.app.dock.leaf(s.app.dock.find(.plan).leaf).?.shown());
    try testing.expect(s.ctx.find_tag("plan_empty") != null);
    try testing.expectEqual(app_file.Intent.read_plan, s.app.take_intent());

    // Populate two plans via wire result.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const p1_steps = [_]wire.PlanStep{
        .{ .step = 1, .title = "First step", .state = .done, .worker = "w1" },
        .{ .step = 2, .title = "Second step", .state = .active, .worker = "w2" },
    };
    const p2_steps = [_]wire.PlanStep{
        .{ .step = 1, .title = "Older step", .state = .done },
    };
    const wire_plans = [_]wire.Plan{
        .{ .id = 5, .title = "Active roadmap", .state = .open, .steps = &p1_steps },
        .{ .id = 2, .title = "Archive plan", .state = .done, .steps = &p2_steps },
    };
    const out = try s.app.plan.apply_wire(
        gpa,
        arena_state.allocator(),
        "/project",
        s.app.current(),
        .{ .plans = &wire_plans },
    );
    try s.app.apply_plan_outcome(out);
    try s.draw();

    try testing.expect(s.ctx.find_tag("plan_header") != null);
    try testing.expect(s.ctx.find_tag("plan_copy") != null);
    try testing.expect(s.ctx.find_tag("plan_export") != null);
    try testing.expect(s.ctx.find_tag("plan_others") != null);

    // Copy puts Markdown on clipboard and pushes "Copied" toast.
    try s.click_tag("plan_copy");
    const clip = s.renderer.clipboard_text();
    try testing.expect(std.mem.startsWith(u8, clip, "# P5 · Active roadmap"));
    try testing.expect(s.app.toasts.count >= 1);
    try testing.expectEqualStrings("Copied", s.app.toasts.items()[s.app.toasts.count - 1].text());

    // Export sets export_pending and writes file via perform_plan_export.
    try s.click_tag("plan_export");
    try testing.expectEqual(@as(?i64, 5), s.app.plan.export_pending);
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    try testing.expect(s.app.perform_plan_export(io, null, dir_path, true));
    try testing.expectEqual(@as(?i64, null), s.app.plan.export_pending);
    const saved = try tmp.dir.readFileAlloc(io, "ymir-plan-P5.md", gpa, .limited(64 * 1024));
    defer gpa.free(saved);
    try testing.expect(std.mem.find(u8, saved, "First step") != null);

    // Selecting another plan switches view.shown and asks for read_plan.
    try s.click_tag("plan_other_2");
    try testing.expectEqual(@as(i64, 2), s.app.plan.pick);
    try testing.expectEqual(@as(i64, 2), s.app.plan.shown);
    try testing.expectEqual(app_file.Intent.read_plan, s.app.take_intent());

    // Shortcut 'P' in add-view menu also selects Plan view.
    s.app.dock.show(.chat);
    try s.draw();
    try s.click_tag("center_plus");
    try s.char_key('p');
    try testing.expectEqual(.plan, s.app.dock.leaf(s.app.dock.find(.plan).leaf).?.shown());
}

// reference: src/gui/app_plan_progress.odin:17-84 (worker_progress_text, worker_progress_detail)
test "plan_view: worker_progress_text_buf and worker_progress_detail_buf match reference" {
    var pv: plan_view.PlanView = .{};
    defer pv.deinit(gpa);

    const p1_steps = [_]wire.PlanStep{
        .{ .step = 1, .title = "Read", .state = .done, .worker = "main" },
        .{
            .step = 2,
            .title = "Write",
            .state = .done,
            .worker = "yw_s",
            .brief = "Review pending.",
        },
        .{ .step = 3, .title = "Wire", .state = .todo },
    };
    const p3_steps = [_]wire.PlanStep{
        .{ .step = 1, .title = "Impl", .state = .done, .worker = "yw_s" },
        .{ .step = 2, .title = "Remaining", .state = .todo },
    };
    const wire_plans = [_]wire.Plan{
        .{ .id = 3, .title = "Own plan", .session = "yw_s", .state = .open, .steps = &p3_steps },
        .{ .id = 1, .title = "Parent plan", .session = "ppp", .state = .open, .steps = &p1_steps },
    };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    _ = try pv.apply_wire(
        gpa,
        arena_state.allocator(),
        "/project",
        null,
        .{ .plans = &wire_plans },
    );

    var owned_buf: [16]i64 = undefined;
    const owned = pv.owned_plans_for("yw_s", &owned_buf);
    try testing.expectEqual(@as(i64, 3), owned.active);
    try testing.expectEqual(@as(usize, 1), owned.all.len);

    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "Parent plan P1 · scope unknown",
        plan_view.worker_progress_text_buf(&pv, 1, 0, 0, "waiting", &buf),
    );
    try testing.expectEqualStrings(
        "Assigned step 2: done",
        plan_view.worker_progress_text_buf(&pv, 1, 2, 3, "yw_s", &buf),
    );
    var detail_buf: [1024]u8 = undefined;
    const detail = plan_view.worker_progress_detail_buf(&pv, 1, 2, 3, "yw_s", &detail_buf);
    try testing.expect(std.mem.find(u8, detail, "Assigned step 2: done · Parent plan P1") != null);
    try testing.expect(
        std.mem.find(u8, detail, "Next / boundary: step 2 (done). Owner: yw_s.") != null,
    );
    try testing.expect(std.mem.find(u8, detail, "no eligible owned step") != null);
}
