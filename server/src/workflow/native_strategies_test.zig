//! Unit tests for S6 native Zig strategy workflows: `review`, `review_panel`, `finding`,
//! `finding_fan`, `design`, `docs`, group policies (`one_for_all`, `rest_for_one`),
//! deterministic finding verifier, and crash recovery replay across checkpoints.

const std = @import("std");
const testing = std.testing;
const branch_ledger = @import("../subagent/branch_ledger.zig");

const run_module = @import("../subagent/run.zig");
const strategy = @import("../subagent/strategy.zig");
const subagents_db = @import("../subagent/db.zig");
const journal = @import("journal.zig");
const native = @import("native.zig");
const runtime = @import("runtime.zig");

const MAX_CHILDREN: usize = 16;
const MAX_CANCELS: usize = 16;

const EXEC_ROUTES = [_]strategy.RouteEntry{
    .{ .model = "mock/exec-primary", .effort = .medium },
    .{ .model = "mock/exec-backup", .effort = .medium },
};

const THINK_ROUTES = [_]strategy.RouteEntry{
    .{ .model = "mock/think-primary", .effort = .high },
    .{ .model = "mock/think-backup", .effort = .high },
};

fn test_route_table() strategy.RouteTable {
    var table: strategy.RouteTable = .empty;
    table.set(.exec, &EXEC_ROUTES);
    table.set(.think, &THINK_ROUTES);
    return table;
}

fn copy_trunc(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

const StartedSpec = struct {
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    kind: run_module.TaskKind = .code,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    model_buf: [64]u8 = undefined,
    model_len: usize = 0,
    effort: ?strategy.Effort = null,
    worktree: bool = false,
    handoff_buf: [256]u8 = undefined,
    handoff_len: usize = 0,
    task_buf: [1024]u8 = undefined,
    task_len: usize = 0,

    fn id(self: *const StartedSpec) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn name(self: *const StartedSpec) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn model(self: *const StartedSpec) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    fn handoff(self: *const StartedSpec) []const u8 {
        return self.handoff_buf[0..self.handoff_len];
    }

    fn task(self: *const StartedSpec) []const u8 {
        return self.task_buf[0..self.task_len];
    }
};

const CancelledChild = struct {
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    reason_buf: [256]u8 = undefined,
    reason_len: usize = 0,

    fn id(self: *const CancelledChild) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn reason(self: *const CancelledChild) []const u8 {
        return self.reason_buf[0..self.reason_len];
    }
};

const StrategyHost = struct {
    children: [MAX_CHILDREN]runtime.ChildStatus = undefined,
    child_ids: [MAX_CHILDREN][64]u8 = undefined,
    child_id_lens: [MAX_CHILDREN]usize = @splat(0),
    child_count: usize = 0,

    started: [MAX_CHILDREN]StartedSpec = undefined,
    start_calls: u32 = 0,
    lookup_calls: u32 = 0,
    cancel_calls: u32 = 0,
    cancels: [MAX_CANCELS]CancelledChild = undefined,
    inspect_calls: u32 = 0,
    check_calls: u32 = 0,
    prove_calls: u32 = 0,
    classify_calls: u32 = 0,
    commit_wip_calls: u32 = 0,
    verifier_calls: u32 = 0,
    decisions_calls: u32 = 0,

    refuse_start_index: ?u32 = null,
    refuse_start_reason: []const u8 = "refused by policy",

    tree_state: native.TreeState = .{ .branch = "feat/s6", .dirty = false },
    check_result: native.CheckResult = .passed,
    risk: native.RiskClassification = .{},
    verifier_result: native.VerifierResult = .{ .exit_code = 0, .tail = "verified ok" },
    last_verifier_cmd_buf: [256]u8 = undefined,
    last_verifier_cmd_len: usize = 0,
    provide_verifier_cb: bool = true,
    provide_check_cb: bool = true,
    open_decisions: []const []const u8 = &.{},
    provide_decisions_cb: bool = false,
    verify_plan_db: ?journal.Db = null,
    verify_plan_owner: []const u8 = "",
    plan_seen_done_before_cancel: bool = false,

    fn callbacks(self: *StrategyHost) native.NativeCallbacks {
        return .{
            .ctx = self,
            .start_child = on_start_child,
            .lookup_child = on_lookup_child,
            .inspect_tree = on_inspect_tree,
            .run_check = if (self.provide_check_cb) on_run_check else null,
            .commit_wip = on_commit_wip,
            .check_red_green = on_check_red_green,
            .classify_risk = on_classify_risk,
            .cancel_child = on_cancel_child,
            .run_verifier = if (self.provide_verifier_cb) on_run_verifier else null,
            .collect_open_decisions = if (self.provide_decisions_cb)
                on_collect_open_decisions
            else
                null,
        };
    }

    fn last_verifier_cmd(self: *const StrategyHost) []const u8 {
        return self.last_verifier_cmd_buf[0..self.last_verifier_cmd_len];
    }

    fn find_child_index(self: *const StrategyHost, id: []const u8) ?usize {
        for (0..self.child_count) |i| {
            if (std.mem.eql(u8, self.child_ids[i][0..self.child_id_lens[i]], id)) {
                return i;
            }
        }
        return null;
    }

    fn set_child_status(self: *StrategyHost, id: []const u8, status: runtime.ChildStatus) void {
        const idx = self.find_child_index(id).?;
        var updated = status;
        updated.id = self.child_ids[idx][0..self.child_id_lens[idx]];
        self.children[idx] = updated;
    }

    fn insert_child(self: *StrategyHost, id: []const u8, status: runtime.ChildStatus) void {
        const idx = self.child_count;
        self.child_count += 1;
        self.child_id_lens[idx] = copy_trunc(&self.child_ids[idx], id);
        var updated = status;
        updated.id = self.child_ids[idx][0..self.child_id_lens[idx]];
        self.children[idx] = updated;
    }

    fn was_cancelled(self: *const StrategyHost, id: []const u8) bool {
        for (self.cancels[0..self.cancel_calls]) |c| {
            if (std.mem.eql(u8, c.id(), id)) return true;
        }
        return false;
    }

    fn on_start_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        const call_idx = self.start_calls;
        self.start_calls += 1;

        var rec: StartedSpec = .{
            .kind = spec.kind,
            .effort = spec.effort,
            .worktree = spec.worktree,
        };
        rec.id_len = copy_trunc(&rec.id_buf, spec.id);
        rec.name_len = copy_trunc(&rec.name_buf, spec.name);
        rec.model_len = copy_trunc(&rec.model_buf, spec.model);
        rec.handoff_len = copy_trunc(&rec.handoff_buf, spec.handoff);
        rec.task_len = copy_trunc(&rec.task_buf, spec.task);
        self.started[call_idx] = rec;

        if (self.refuse_start_index) |refuse_at| {
            if (call_idx == refuse_at) {
                return .{ .refused = self.refuse_start_reason };
            }
        }

        self.insert_child(spec.id, .{
            .id = spec.id,
            .state = .running,
            .status = .none,
        });
        return .{ .ok = try arena.dupe(u8, spec.id) };
    }

    fn on_lookup_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.lookup_calls += 1;
        const idx = self.find_child_index(id) orelse return null;
        var st = self.children[idx];
        st.id = try arena.dupe(u8, id);
        return st;
    }

    fn on_cancel_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
        reason: []const u8,
    ) runtime.CallbackError!void {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        if (self.cancel_calls == 0) {
            if (self.verify_plan_db) |db| {
                const steps = journal.journal_load(db, arena, self.verify_plan_owner) catch
                    return error.Failed;
                for (steps) |st| {
                    if (st.verb == .decide and st.state == .done and
                        std.mem.indexOf(u8, st.input, "\"cancel_plan\"") != null)
                    {
                        self.plan_seen_done_before_cancel = true;
                        break;
                    }
                }
            }
        }
        const idx = self.cancel_calls;
        self.cancel_calls += 1;
        var rec: CancelledChild = .{};
        rec.id_len = copy_trunc(&rec.id_buf, id);
        rec.reason_len = copy_trunc(&rec.reason_buf, reason);
        self.cancels[idx] = rec;

        if (self.find_child_index(id)) |child_idx| {
            self.children[child_idx].state = .cancelled;
            self.children[child_idx].end_cause = .cancelled;
        }
    }

    fn on_inspect_tree(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.TreeState {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.inspect_calls += 1;
        return self.tree_state;
    }

    fn on_run_check(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.check_calls += 1;
        return self.check_result;
    }

    fn on_commit_wip(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.WipCommitResult {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.commit_wip_calls += 1;
        return .{ .committed = .{ .branch = "feat/wip", .head = "wip001" } };
    }

    fn on_check_red_green(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RedGreenProof {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.prove_calls += 1;
        return .{};
    }

    fn on_classify_risk(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RiskClassification {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.classify_calls += 1;
        return self.risk;
    }

    fn on_run_verifier(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        req: native.VerifierRequest,
    ) runtime.CallbackError!native.VerifierResult {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.verifier_calls += 1;
        self.last_verifier_cmd_len = copy_trunc(&self.last_verifier_cmd_buf, req.command);
        return self.verifier_result;
    }

    fn on_collect_open_decisions(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError![]const []const u8 {
        const self: *StrategyHost = @ptrCast(@alignCast(ctx));
        self.decisions_calls += 1;
        return self.open_decisions;
    }
};

test "native workflow: review returns typed approve and changes with blockers and never writes" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Case 1: approve on think route, worktree = false, zero write/check callbacks.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006001",
            .workflow = .review,
            .task = "audit patch",
            .review_tip = "abc1234",
            .route_table = test_route_table(),
            .worktree = true, // strategy must force read-only worktree = false
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        switch (r1) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.subagent, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expect(!host.started[0].worktree);
        try testing.expectEqual(run_module.TaskKind.review, host.started[0].kind);
        try testing.expectEqualStrings("mock/think-primary", host.started[0].model());
        try testing.expect(std.mem.indexOf(u8, host.started[0].task(), "abc1234") != null);

        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "clean diff, ready to merge",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .reviewed => |rev| {
                    try testing.expectEqual(branch_ledger.Verdict.approve, rev.verdict);
                    try testing.expectEqual(@as(usize, 0), rev.blockers.len);
                    try testing.expectEqualStrings("clean diff, ready to merge", rev.summary);
                },
                .passed, .blocked => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.inspect_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
        try testing.expectEqual(@as(u32, 0), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 0), host.prove_calls);
        try testing.expectEqual(@as(u32, 0), host.classify_calls);
    }

    // Case 2: changes with deduped blockers + S4 quota fallback without WIP commit.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006002",
            .workflow = .review,
            .task = "audit fallback",
            .route_table = test_route_table(),
            .now_ms = 2_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqualStrings("mock/think-primary", host.started[0].model());

        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .failed,
            .end_cause = .quota,
            .@"error" = "quota hit",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.subagent, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 2), host.start_calls);
        try testing.expectEqual(@as(u32, 0), host.commit_wip_calls);
        try testing.expect(!host.started[1].worktree);
        try testing.expectEqualStrings("mock/think-backup", host.started[1].model());

        host.set_child_status(host.started[1].id(), .{
            .id = host.started[1].id(),
            .state = .done,
            .status = .issues,
            .verdict = .changes,
            .result = "- missing negative test\n* race on shutdown\n- missing negative test",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |outcome| switch (outcome) {
                .reviewed => |rev| {
                    try testing.expectEqual(branch_ledger.Verdict.changes, rev.verdict);
                    try testing.expectEqual(@as(usize, 2), rev.blockers.len);
                    try testing.expectEqualStrings("missing negative test", rev.blockers[0]);
                    try testing.expectEqualStrings("race on shutdown", rev.blockers[1]);
                },
                .passed, .blocked => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // Case 3: missing verdict and child failure both end blocked(review_failed).
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006003",
            .workflow = .review,
            .task = "missing verdict",
            .route_table = test_route_table(),
            .now_ms = 3_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .verdict = null,
            .result = "looks okay maybe",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.review_failed, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }

    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006004",
            .workflow = .review,
            .task = "crashed reviewer",
            .route_table = test_route_table(),
            .now_ms = 4_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .failed,
            .end_cause = .crash,
            .@"error" = "reviewer crashed",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.review_failed, b.cause);
                    try testing.expectEqualStrings("reviewer crashed", b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "native workflow: review_panel all approve, deduped changes merge, and one_for_all cancel" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Case 1: all 3 approve -> merged .approve with 0 blockers.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006101",
            .workflow = .review_panel,
            .task = "review release candidate",
            .review_tip = "tip999",
            .route_table = test_route_table(),
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        switch (r1) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.children, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        for (0..3) |i| {
            try testing.expect(!host.started[i].worktree);
            try testing.expectEqual(run_module.TaskKind.review, host.started[i].kind);
            try testing.expectEqualStrings("mock/think-primary", host.started[i].model());
            try testing.expect(std.mem.indexOf(u8, host.started[i].task(), "tip999") != null);
        }
        try testing.expectEqualStrings("review-policy", host.started[0].name());
        try testing.expectEqualStrings("review-tests", host.started[1].name());
        try testing.expectEqualStrings("review-behavior", host.started[2].name());

        for (0..3) |i| {
            host.set_child_status(host.started[i].id(), .{
                .id = host.started[i].id(),
                .state = .done,
                .status = .pass,
                .verdict = .approve,
                .result = "approved",
            });
        }

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .reviewed => |rev| {
                    try testing.expectEqual(branch_ledger.Verdict.approve, rev.verdict);
                    try testing.expectEqual(@as(usize, 0), rev.blockers.len);
                },
                .passed, .blocked => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.cancel_calls);
    }

    // Case 2: one .changes + two .approve, and deduping identical blockers across members.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006102",
            .workflow = .review_panel,
            .task = "check blockers merge",
            .review_scopes = &.{ .policy, .tests, .behavior },
            .route_table = test_route_table(),
            .now_ms = 2_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);

        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .issues,
            .verdict = .changes,
            .result = "- missing guard\n- duplicate blocker",
        });
        host.set_child_status(host.started[1].id(), .{
            .id = host.started[1].id(),
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "tests fine",
        });
        host.set_child_status(host.started[2].id(), .{
            .id = host.started[2].id(),
            .state = .done,
            .status = .issues,
            .verdict = .changes,
            .result = "duplicate blocker\n* wrong status code",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .reviewed => |rev| {
                    try testing.expectEqual(branch_ledger.Verdict.changes, rev.verdict);
                    try testing.expectEqual(@as(usize, 3), rev.blockers.len);
                    try testing.expectEqualStrings("missing guard", rev.blockers[0]);
                    try testing.expectEqualStrings("duplicate blocker", rev.blockers[1]);
                    try testing.expectEqualStrings("wrong status code", rev.blockers[2]);
                },
                .passed, .blocked => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // Case 3: one failed member triggers one_for_all cancellation of ALL remaining active members.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006103",
            .workflow = .review_panel,
            .task = "one_for_all cancel",
            .route_table = test_route_table(),
            .now_ms = 3_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);

        // Middle reviewer fails while reviewer 0 AND reviewer 2 are still running.
        host.set_child_status(host.started[1].id(), .{
            .id = host.started[1].id(),
            .state = .failed,
            .end_cause = .crash,
            .@"error" = "tests reviewer died",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.panel_member_failed, b.cause);
                    try testing.expect(
                        std.mem.indexOf(u8, b.detail, "tests reviewer died") != null,
                    );
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }

        // one_for_all must cancel BOTH reviewer 0 (earlier) and reviewer 2 (later)!
        try testing.expectEqual(@as(u32, 2), host.cancel_calls);
        try testing.expect(host.was_cancelled(host.started[0].id()));
        try testing.expect(!host.was_cancelled(host.started[1].id()));
        try testing.expect(host.was_cancelled(host.started[2].id()));

        // Replay after cancellation journaled: zero extra cancel_child calls!
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| try testing.expectEqual(
                    native.BlockCause.panel_member_failed,
                    b.cause,
                ),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 2), host.cancel_calls);
    }

    // Case 4: > 3 scopes rejected as invalid_config without starting any children.
    {
        var host: StrategyHost = .{};
        const too_many = [_]native.ReviewScope{ .policy, .tests, .behavior, .policy };
        var r = try native.step(gpa, .{
            .db = tdb.db,
            .owner = "yw_0000000000006104",
            .workflow = .review_panel,
            .task = "too many",
            .review_scopes = &too_many,
            .route_table = test_route_table(),
            .now_ms = 4_000,
            .callbacks = host.callbacks(),
        });
        defer r.deinit(gpa);
        switch (r) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.invalid_config, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.start_calls);
    }
}

test "native workflow: finding read-only think subagent and deterministic verifier attachment" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Case 1: finding without verifier command.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006201",
            .workflow = .finding,
            .task = "explain retry bug",
            .route_table = test_route_table(),
            .worktree = true, // must force worktree = false
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expect(!host.started[0].worktree);
        try testing.expectEqual(run_module.TaskKind.investigate, host.started[0].kind);
        try testing.expectEqualStrings("mock/think-primary", host.started[0].model());

        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .result = "root cause: stale timer handle at retry.zig:84",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .passed => |summary| try testing.expectEqualStrings(
                    "root cause: stale timer handle at retry.zig:84",
                    summary,
                ),
                .blocked, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.verifier_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }

    // Case 2: finding with pinned verifier_command attaches exit & tail without extra model turn.
    {
        var host: StrategyHost = .{
            .verifier_result = .{
                .exit_code = 2,
                .tail = "FAIL: test_retry_backoff expected 3 got 2",
            },
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006202",
            .workflow = .finding,
            .task = "reproduce backoff mismatch",
            .verifier_command = "zig build test_server -Dfilter=retry_backoff",
            .route_table = test_route_table(),
            .now_ms = 2_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .result = "backoff counter resets one step early",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .passed => |summary| {
                    try testing.expect(
                        std.mem.indexOf(u8, summary, "backoff counter resets one step early") !=
                            null,
                    );
                    try testing.expect(std.mem.indexOf(u8, summary, "exit 2") != null);
                    try testing.expect(
                        std.mem.indexOf(u8, summary, "FAIL: test_retry_backoff expected 3 got 2") !=
                            null,
                    );
                },
                .blocked, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        // Exactly 1 subagent round (no second model turn!) and 1 verifier invocation.
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.verifier_calls);
        try testing.expectEqualStrings(
            "zig build test_server -Dfilter=retry_backoff",
            host.last_verifier_cmd(),
        );

        // Replay after verifier completes: zero re-invocations!
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.verifier_calls);
    }

    // Case 3: missing run_verifier refuses cleanly as invalid_config and NEVER runs run_check.
    {
        var host: StrategyHost = .{
            .provide_verifier_cb = false,
            .provide_check_cb = true,
            .check_result = .{ .failed = .{ .exit_code = 1, .output = "wrong check command" } },
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006203",
            .workflow = .finding,
            .task = "missing verifier callback",
            .verifier_command = "zig build test_server -Dfilter=specific",
            .route_table = test_route_table(),
            .now_ms = 3_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .result = "finding body",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.invalid_config, b.cause);
                    try testing.expect(
                        std.mem.indexOf(u8, b.detail, "no verifier callback") != null,
                    );
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.check_calls);
        try testing.expectEqual(@as(u32, 0), host.verifier_calls);
        try testing.expectEqual(@as(u32, 1), host.start_calls);

        // Replay after missing_config journaled: still blocked(.invalid_config) with zero calls!
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.invalid_config, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.check_calls);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
    }
}

test "native workflow: finding_fan blocks when a member passes with an empty body" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const questions = [_][]const u8{ "Where is the first part?", "Where is the second part?" };

    // `filed` is true when the empty member has a handoff body in the db: the fan then passes.
    for ([_]bool{ false, true }, [_][]const u8{
        "yw_0000000000006311",
        "yw_0000000000006312",
    }) |filed, owner| {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .finding_fan,
            .task = "join two parts",
            .sub_questions = &questions,
            .route_table = test_route_table(),
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), host.start_calls);

        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .answer = "the first part is in native.zig",
        });
        // The second member ends `done` and `pass` with no answer and no report line.
        host.set_child_status(host.started[1].id(), .{
            .id = host.started[1].id(),
            .state = .done,
            .status = .pass,
        });
        if (filed) try subagents_db.handoff_put(tdb.db, .{
            .run = host.started[1].id(),
            .status = .pass,
            .summary = "the second part",
            .body = "the second part\n\nfindings:\n- it is in runtime.zig",
            .created_at = 1_500,
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        host.set_child_status(host.started[2].id(), .{
            .id = host.started[2].id(),
            .state = .done,
            .status = .pass,
            .result = "both parts joined",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        const outcome = switch (r3) {
            .done => |outcome| outcome,
            .wait, .failed => return error.TestUnexpectedResult,
        };
        if (filed) switch (outcome) {
            .passed => |summary| try testing.expectEqualStrings("both parts joined", summary),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        } else switch (outcome) {
            .blocked => |blocked| {
                try testing.expectEqual(native.BlockCause.fan_member_failed, blocked.cause);
                try testing.expectEqualStrings(
                    try std.fmt.bufPrint(
                        &detail_buffer,
                        "fan member {s} completed with an empty handoff body",
                        .{host.started[1].id()},
                    ),
                    blocked.detail,
                );
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        }
    }
}

var detail_buffer: [128]u8 = undefined;

test "native workflow: finding_fan runs exec fan before think synthesis and rest_for_one" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const questions = [_][]const u8{
        "Where is route fallback implemented?",
        "How does journal replay match args_hash?",
        "Which callback cancels active children?",
        "What enforces max fan-out size?",
    };

    // Case 1: 4 exec sub-questions must ALL finish before think synthesis starts.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006301",
            .workflow = .finding_fan,
            .task = "map native workflow internals",
            .sub_questions = &questions,
            .route_table = test_route_table(),
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        switch (r1) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.children, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 4), host.start_calls);
        for (0..4) |i| {
            try testing.expect(!host.started[i].worktree);
            try testing.expectEqual(run_module.TaskKind.investigate, host.started[i].kind);
            try testing.expectEqualStrings("mock/exec-primary", host.started[i].model());
        }

        // Complete 3 of 4 sub-questions; assert synthesis is NOT started while q4 is still running!
        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .answer = "fallback in native.zig:788",
        });
        host.set_child_status(host.started[1].id(), .{
            .id = host.started[1].id(),
            .state = .done,
            .status = .pass,
            .answer = "Wyhash over canonical JSON",
        });
        host.set_child_status(host.started[2].id(), .{
            .id = host.started[2].id(),
            .state = .done,
            .status = .pass,
            .answer = "NativeCallbacks.cancel_child",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.children, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 4), host.start_calls);

        // Complete q4 -> now ONE think synthesis subagent starts with all 4 answers in its brief!
        host.set_child_status(host.started[3].id(), .{
            .id = host.started[3].id(),
            .state = .done,
            .status = .pass,
            .answer = "MAX_FINDING_FAN_MEMBERS = 4",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.subagent, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 5), host.start_calls);
        try testing.expect(!host.started[4].worktree);
        try testing.expectEqualStrings("mock/think-primary", host.started[4].model());
        try testing.expectEqualStrings("finding-synthesis", host.started[4].name());

        const synth_brief = host.started[4].task();
        try testing.expect(std.mem.indexOf(u8, synth_brief, "fallback in native.zig:788") != null);
        try testing.expect(std.mem.indexOf(u8, synth_brief, "Wyhash over canonical JSON") != null);
        try testing.expect(
            std.mem.indexOf(u8, synth_brief, "NativeCallbacks.cancel_child") != null,
        );
        try testing.expect(std.mem.indexOf(u8, synth_brief, "MAX_FINDING_FAN_MEMBERS = 4") != null);

        host.set_child_status(host.started[4].id(), .{
            .id = host.started[4].id(),
            .state = .done,
            .status = .pass,
            .result = "synthesized full map of native workflows",
        });

        var r4 = try native.step(gpa, opts);
        defer r4.deinit(gpa);
        switch (r4) {
            .done => |outcome| switch (outcome) {
                .passed => |summary| try testing.expectEqualStrings(
                    "synthesized full map of native workflows",
                    summary,
                ),
                .blocked, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // Case 2: rest_for_one cancels ONLY later dependent members (j > failed_idx), not earlier ones.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006302",
            .workflow = .finding_fan,
            .task = "test rest_for_one",
            .sub_questions = &questions,
            .route_table = test_route_table(),
            .now_ms = 2_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 4), host.start_calls);

        // q1 (idx 0) running, q2 (idx 1) fails, q3 (idx 2) and q4 (idx 3) running.
        host.set_child_status(host.started[1].id(), .{
            .id = host.started[1].id(),
            .state = .failed,
            .end_cause = .tool,
            .@"error" = "q2 search failed",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.fan_member_failed, b.cause);
                    try testing.expectEqualStrings("q2 search failed", b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }

        // rest_for_one: q3 and q4 cancelled, q1 (earlier) NOT cancelled, synthesis NOT started!
        try testing.expectEqual(@as(u32, 4), host.start_calls);
        try testing.expectEqual(@as(u32, 2), host.cancel_calls);
        try testing.expect(!host.was_cancelled(host.started[0].id()));
        try testing.expect(!host.was_cancelled(host.started[1].id()));
        try testing.expect(host.was_cancelled(host.started[2].id()));
        try testing.expect(host.was_cancelled(host.started[3].id()));
    }

    // Case 3: 0 or 5 sub-questions -> blocked(invalid_config).
    {
        var host: StrategyHost = .{};
        var r_empty = try native.step(gpa, .{
            .db = tdb.db,
            .owner = "yw_0000000000006303",
            .workflow = .finding_fan,
            .task = "empty",
            .sub_questions = &.{},
            .route_table = test_route_table(),
            .now_ms = 3_000,
            .callbacks = host.callbacks(),
        });
        defer r_empty.deinit(gpa);
        switch (r_empty) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.invalid_config, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }

        const five = [_][]const u8{ "q1", "q2", "q3", "q4", "q5" };
        var r_many = try native.step(gpa, .{
            .db = tdb.db,
            .owner = "yw_0000000000006304",
            .workflow = .finding_fan,
            .task = "too many",
            .sub_questions = &five,
            .route_table = test_route_table(),
            .now_ms = 3_100,
            .callbacks = host.callbacks(),
        });
        defer r_many.deinit(gpa);
        switch (r_many) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.invalid_config, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.start_calls);
    }
}

test "native workflow: design runs on think, skips red/green, always reviews, surfaces decisions" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const doc_decisions = [_][]const u8{
        "Choose default retention window: 7 days or 30 days?",
        "Allow user opt-out in project settings?",
    };
    var host: StrategyHost = .{
        .risk = .{}, // completely non-risky diff!
        .provide_decisions_cb = true,
        .open_decisions = &doc_decisions,
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = "yw_0000000000006401",
        .workflow = .design,
        .task = "draft retention design doc",
        .route_table = test_route_table(),
        .now_ms = 1_000,
        .callbacks = host.callbacks(),
    };

    // 1. Design subagent starts on `think` route with worktree = true and kind = .design.
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    switch (r1) {
        .wait => |w| try testing.expectEqual(run_module.WaitKind.subagent, w.kind),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expect(host.started[0].worktree);
    try testing.expectEqual(run_module.TaskKind.design, host.started[0].kind);
    try testing.expectEqualStrings("mock/think-primary", host.started[0].model());

    // 2. Non-risky doc diff -> check runs, red/green skipped, review always runs.
    host.set_child_status(host.started[0].id(), .{
        .id = host.started[0].id(),
        .state = .done,
        .status = .pass,
        .branch = "feat/design-doc",
        .head = "des001",
        .result = "wrote docs/design/retention.md",
        .answer = "- Open decision: Allow user opt-out in project settings?\n" ++
            "- Open decision: Keep legacy bundle format for one release?",
    });

    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    switch (r2) {
        .wait => |w| try testing.expectEqual(run_module.WaitKind.subagent, w.kind),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqual(@as(u32, 0), host.prove_calls);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expect(!host.started[1].worktree);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);
    try testing.expectEqualStrings("mock/think-primary", host.started[1].model());

    // 3. Reviewer approves -> ends ready with deduplicated open user decisions surfaced.
    host.set_child_status(host.started[1].id(), .{
        .id = host.started[1].id(),
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "design doc is clear",
    });

    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |outcome| {
            try testing.expectEqual(native.LaneOutcome.ready, native.lane_outcome(outcome));
            switch (outcome) {
                .passed => |summary| {
                    try testing.expect(std.mem.indexOf(u8, summary, "des001") != null);
                    try testing.expect(
                        std.mem.indexOf(u8, summary, "open user decisions:") != null,
                    );
                    try testing.expect(
                        std.mem.indexOf(u8, summary, "Choose default retention window") != null,
                    );
                    try testing.expect(
                        std.mem.indexOf(u8, summary, "Keep legacy bundle format") != null,
                    );
                    // Duplicate decision across callback and subagent answer appears only once.
                    const needle = "Allow user opt-out in project settings?";
                    const first = std.mem.indexOf(u8, summary, needle) orelse
                        return error.TestUnexpectedResult;
                    try testing.expect(
                        std.mem.indexOfPos(u8, summary, first + needle.len, needle) == null,
                    );
                },
                .blocked, .reviewed => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }
    // No extra subagent started to answer open decisions!
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.decisions_calls);
}

test "native workflow: docs runs on exec, skips red/green, skips review when non-risky" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Case 1: non-risky docs diff -> exec work, doc check, NO red/green, NO review -> ready.
    {
        var host: StrategyHost = .{
            .risk = .{},
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006501",
            .workflow = .docs,
            .task = "update docs/testing.md",
            .route_table = test_route_table(),
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expect(host.started[0].worktree);
        try testing.expectEqual(run_module.TaskKind.docs, host.started[0].kind);
        try testing.expectEqualStrings("mock/exec-primary", host.started[0].model());

        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .branch = "feat/docs-update",
            .head = "doc101",
            .result = "updated docs/testing.md",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |outcome| {
                try testing.expectEqual(native.LaneOutcome.ready, native.lane_outcome(outcome));
                switch (outcome) {
                    .passed => |summary| try testing.expect(
                        std.mem.indexOf(u8, summary, "doc101") != null,
                    ),
                    .blocked, .reviewed => return error.TestUnexpectedResult,
                }
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.check_calls);
        try testing.expectEqual(@as(u32, 0), host.prove_calls);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
    }

    // Case 2: risky docs diff -> triggers 1 review on think before ready.
    {
        const risk_reasons = [_][]const u8{"touches security documentation"};
        var host: StrategyHost = .{
            .risk = .{ .reasons = &risk_reasons },
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006502",
            .workflow = .docs,
            .task = "update auth doc",
            .route_table = test_route_table(),
            .now_ms = 2_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .done,
            .status = .pass,
            .branch = "feat/docs-risky",
            .head = "doc202",
            .result = "updated security auth doc",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.subagent, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.prove_calls);
        try testing.expectEqual(@as(u32, 2), host.start_calls);
        try testing.expect(!host.started[1].worktree);
        try testing.expectEqualStrings("mock/think-primary", host.started[1].model());

        host.set_child_status(host.started[1].id(), .{
            .id = host.started[1].id(),
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "accurate",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |outcome| try testing.expectEqual(
                native.LaneOutcome.ready,
                native.lane_outcome(outcome),
            ),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "native workflow: crash recovery replay across review_panel and finding_fan checkpoints" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // A. review_panel crash between member 0 start_child and journal_child, then mid-panel crash.
    {
        const owner = "yw_0000000000006601";
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .review_panel,
            .task = "crash recovery panel",
            .review_tip = "tip_cr1",
            .route_table = test_route_table(),
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        const id0 = try gpa.dupe(u8, host.started[0].id());
        defer gpa.free(id0);
        const id1 = try gpa.dupe(u8, host.started[1].id());
        defer gpa.free(id1);
        const id2 = try gpa.dupe(u8, host.started[2].id());
        defer gpa.free(id2);

        // Simulate crash before journal_child committed on step 1 (blank child column in DB).
        try journal.journal_child(tdb.db, .{ .run = owner, .n = 1 }, "");

        // Replay must find existing child via lookup_child(derived_id) with ZERO extra start_child!
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.children, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 3), host.start_calls);

        // Finish member 0 and member 2; crash/replay while member 1 is still running.
        host.set_child_status(id0, .{
            .id = id0,
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "policy ok",
        });
        host.set_child_status(id2, .{
            .id = id2,
            .state = .done,
            .status = .issues,
            .verdict = .changes,
            .result = "fix edge case",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.children, w.kind),
            else => return error.TestUnexpectedResult,
        }

        // Finish member 1 -> merged .changes with 1 blocker.
        host.set_child_status(id1, .{
            .id = id1,
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "tests ok",
        });

        var r4 = try native.step(gpa, opts);
        defer r4.deinit(gpa);
        switch (r4) {
            .done => |outcome| switch (outcome) {
                .reviewed => |rev| {
                    try testing.expectEqual(branch_ledger.Verdict.changes, rev.verdict);
                    try testing.expectEqual(@as(usize, 1), rev.blockers.len);
                    try testing.expectEqualStrings("fix edge case", rev.blockers[0]);
                },
                .passed, .blocked => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }

        // Replay after all steps done: ZERO lookup/start calls!
        const lookups_before = host.lookup_calls;
        var r5 = try native.step(gpa, opts);
        defer r5.deinit(gpa);
        switch (r5) {
            .done => |outcome| switch (outcome) {
                .reviewed => |rev| try testing.expectEqual(
                    branch_ledger.Verdict.changes,
                    rev.verdict,
                ),
                .passed, .blocked => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        try testing.expectEqual(lookups_before, host.lookup_calls);
    }

    // B. finding_fan crash checkpoints across sub-questions and synthesis.
    {
        const owner = "yw_0000000000006602";
        const qs = [_][]const u8{ "Sub-q A", "Sub-q B" };
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .finding_fan,
            .task = "crash recovery fan",
            .sub_questions = &qs,
            .route_table = test_route_table(),
            .now_ms = 2_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), host.start_calls);
        const q0 = try gpa.dupe(u8, host.started[0].id());
        defer gpa.free(q0);
        const q1 = try gpa.dupe(u8, host.started[1].id());
        defer gpa.free(q1);

        // Simulate crash before journal_child committed on step 2.
        try journal.journal_child(tdb.db, .{ .run = owner, .n = 2 }, "");
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), host.start_calls);

        // Complete both sub-questions -> synthesis starts at step 3.
        host.set_child_status(q0, .{
            .id = q0,
            .state = .done,
            .status = .pass,
            .answer = "answer A",
        });
        host.set_child_status(q1, .{
            .id = q1,
            .state = .done,
            .status = .pass,
            .answer = "answer B",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        const synth_id = try gpa.dupe(u8, host.started[2].id());
        defer gpa.free(synth_id);

        // Simulate crash between synthesis start_child and journal_child (step 3).
        try journal.journal_child(tdb.db, .{ .run = owner, .n = 3 }, "");
        var r4 = try native.step(gpa, opts);
        defer r4.deinit(gpa);
        switch (r4) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.subagent, w.kind),
            else => return error.TestUnexpectedResult,
        }
        // Synthesis was NOT double-started!
        try testing.expectEqual(@as(u32, 3), host.start_calls);

        // Complete synthesis -> done, and replay invokes zero callbacks!
        host.set_child_status(synth_id, .{
            .id = synth_id,
            .state = .done,
            .status = .pass,
            .result = "recovered synthesis A+B",
        });

        var r5 = try native.step(gpa, opts);
        defer r5.deinit(gpa);
        switch (r5) {
            .done => |outcome| switch (outcome) {
                .passed => |summary| try testing.expectEqualStrings(
                    "recovered synthesis A+B",
                    summary,
                ),
                .blocked, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }

        const lookups_before = host.lookup_calls;
        var r6 = try native.step(gpa, opts);
        defer r6.deinit(gpa);
        switch (r6) {
            .done => |outcome| switch (outcome) {
                .passed => |summary| try testing.expectEqualStrings(
                    "recovered synthesis A+B",
                    summary,
                ),
                .blocked, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        try testing.expectEqual(lookups_before, host.lookup_calls);
    }

    // C. finding_fan crash recovery after rest_for_one cancellation step committed.
    {
        const owner = "yw_0000000000006603";
        const qs = [_][]const u8{ "Sub-q 1", "Sub-q 2", "Sub-q 3" };
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .finding_fan,
            .task = "crash recovery cancel",
            .sub_questions = &qs,
            .route_table = test_route_table(),
            .now_ms = 3_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);

        host.set_child_status(host.started[0].id(), .{
            .id = host.started[0].id(),
            .state = .failed,
            .end_cause = .crash,
            .@"error" = "q1 crashed",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(
                    native.BlockCause.fan_member_failed,
                    b.cause,
                ),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 2), host.cancel_calls);

        // Replay after crash post-cancel: identical blocked result and zero extra cancel calls!
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |o| switch (o) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.fan_member_failed, b.cause);
                    try testing.expectEqualStrings("q1 crashed", b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 2), host.cancel_calls);
    }
}

test "native workflow: review_panel per-member S4 route fallback and exhaustion" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Case 1: panel member hits quota on route 0 and succeeds on route 1 without cancelling panel;
    // out-of-order concurrent member fallbacks replay cleanly without divergence.
    {
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006701",
            .workflow = .review_panel,
            .task = "route fallback panel",
            .review_tip = "tip_fb1",
            .route_table = test_route_table(),
            .now_ms = 1_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        const id0 = try gpa.dupe(u8, host.started[0].id());
        defer gpa.free(id0);
        const id1 = try gpa.dupe(u8, host.started[1].id());
        defer gpa.free(id1);
        const id2 = try gpa.dupe(u8, host.started[2].id());
        defer gpa.free(id2);

        // Member 1 (tests) hits quota on route 0 while members 0 and 2 are still running.
        host.set_child_status(id1, .{
            .id = id1,
            .state = .failed,
            .end_cause = .quota,
            .@"error" = "rate limited on primary",
            .answer = "partial tests scan",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.children, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.cancel_calls);
        try testing.expectEqual(@as(u32, 0), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 4), host.start_calls);
        try testing.expectEqualStrings("review-tests", host.started[3].name());
        try testing.expectEqualStrings("mock/think-backup", host.started[3].model());
        try testing.expect(!host.started[3].worktree);
        try testing.expectEqualStrings("partial tests scan", host.started[3].handoff());
        const id1_backup = try gpa.dupe(u8, host.started[3].id());
        defer gpa.free(id1_backup);

        // Member 0 (policy) ALSO hits quota later (out-of-order relative to member 1!)
        // while member 2 finishes with approve.
        host.set_child_status(id0, .{
            .id = id0,
            .state = .failed,
            .end_cause = .login,
            .@"error" = "login expired",
        });
        host.set_child_status(id2, .{
            .id = id2,
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "behavior ok",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .wait => |w| try testing.expectEqual(run_module.WaitKind.children, w.kind),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.cancel_calls);
        try testing.expectEqual(@as(u32, 5), host.start_calls);
        try testing.expectEqualStrings("review-policy", host.started[4].name());
        try testing.expectEqualStrings("mock/think-backup", host.started[4].model());
        try testing.expect(!host.started[4].worktree);
        const id0_backup = try gpa.dupe(u8, host.started[4].id());
        defer gpa.free(id0_backup);

        // Both backup reviewers approve -> whole panel approves with zero cancels!
        host.set_child_status(id0_backup, .{
            .id = id0_backup,
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "policy ok on backup",
        });
        host.set_child_status(id1_backup, .{
            .id = id1_backup,
            .state = .done,
            .status = .pass,
            .verdict = .approve,
            .result = "tests ok on backup",
        });

        var r4 = try native.step(gpa, opts);
        defer r4.deinit(gpa);
        switch (r4) {
            .done => |outcome| switch (outcome) {
                .reviewed => |rev| {
                    try testing.expectEqual(branch_ledger.Verdict.approve, rev.verdict);
                    try testing.expectEqual(@as(usize, 0), rev.blockers.len);
                },
                .passed, .blocked => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.cancel_calls);
        try testing.expectEqual(@as(u32, 0), host.commit_wip_calls);
    }

    // Case 2: member exhausts all think routes + quota waits -> panel cancels live siblings.
    {
        const scopes = [_]native.ReviewScope{ .policy, .tests };
        var host: StrategyHost = .{};
        var now_ms: i64 = 10_000;
        const make_opts = struct {
            fn call(db: journal.Db, h: *StrategyHost, t: i64) native.Options {
                return .{
                    .db = db,
                    .owner = "yw_0000000000006702",
                    .workflow = .review_panel,
                    .task = "exhaust all routes",
                    .review_scopes = &scopes,
                    .route_table = test_route_table(),
                    .now_ms = t,
                    .callbacks = h.callbacks(),
                };
            }
        }.call;

        var r1 = try native.step(gpa, make_opts(tdb.db, &host, now_ms));
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), host.start_calls);
        const sibling_id = try gpa.dupe(u8, host.started[1].id());
        defer gpa.free(sibling_id);

        // Fail every attempt for member 0 with .quota across all routes and MAX_QUOTA_WAITS.
        var last_policy_idx: usize = 0;
        var blocked_ok = false;
        var iter: usize = 0;
        while (iter < 16) : (iter += 1) {
            const fail_id = host.started[last_policy_idx].id();
            host.set_child_status(fail_id, .{
                .id = fail_id,
                .state = .failed,
                .end_cause = .quota,
                .@"error" = "quota still exhausted",
            });
            now_ms += native.DEFAULT_QUOTA_BACKOFF_MS + 1;

            const starts_before = host.start_calls;
            var res = try native.step(gpa, make_opts(tdb.db, &host, now_ms));
            defer res.deinit(gpa);
            switch (res) {
                .wait => {
                    if (host.start_calls > starts_before) {
                        last_policy_idx = host.start_calls - 1;
                    }
                },
                .done => |outcome| switch (outcome) {
                    .blocked => |b| {
                        try testing.expectEqual(native.BlockCause.panel_member_failed, b.cause);
                        try testing.expect(
                            std.mem.indexOf(u8, b.detail, "quota still exhausted") != null,
                        );
                        blocked_ok = true;
                        break;
                    },
                    .passed, .reviewed => return error.TestUnexpectedResult,
                },
                .failed => return error.TestUnexpectedResult,
            }
        }
        try testing.expect(blocked_ok);
        try testing.expectEqual(@as(u32, 1), host.cancel_calls);
        try testing.expect(host.was_cancelled(sibling_id));
    }

    // Case 3: member 0 falls back to route 1, then member 1 crashes -> cancels member 0's backup.
    {
        const scopes = [_]native.ReviewScope{ .policy, .tests };
        var host: StrategyHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000006703",
            .workflow = .review_panel,
            .task = "cancel live backup",
            .review_scopes = &scopes,
            .route_table = test_route_table(),
            .now_ms = 20_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const id0 = try gpa.dupe(u8, host.started[0].id());
        defer gpa.free(id0);
        const id1 = try gpa.dupe(u8, host.started[1].id());
        defer gpa.free(id1);

        host.set_child_status(id0, .{
            .id = id0,
            .state = .failed,
            .end_cause = .quota,
            .@"error" = "primary quota",
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        try testing.expectEqual(@as(u32, 3), host.start_calls);
        const id0_backup = try gpa.dupe(u8, host.started[2].id());
        defer gpa.free(id0_backup);

        // Now member 1 suffers a non-retryable crash while id0_backup is live.
        host.set_child_status(id1, .{
            .id = id1,
            .state = .failed,
            .end_cause = .crash,
            .@"error" = "tests crashed",
        });
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |outcome| switch (outcome) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.panel_member_failed, b.cause);
                    try testing.expect(std.mem.indexOf(u8, b.detail, "tests crashed") != null);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.cancel_calls);
        try testing.expect(host.was_cancelled(id0_backup));
        try testing.expect(!host.was_cancelled(id0));
    }
}

test "native workflow: cancel plan journaled before cancel_child and mid-cancel crash replay" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000006801";
    var host: StrategyHost = .{
        .verify_plan_db = tdb.db,
        .verify_plan_owner = owner,
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .review_panel,
        .task = "mid-cancel crash replay",
        .review_tip = "tip_mc1",
        .route_table = test_route_table(),
        .now_ms = 1_000,
        .callbacks = host.callbacks(),
    };

    // Start all 3 reviewers.
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expectEqual(@as(u32, 3), host.start_calls);
    const id0 = try gpa.dupe(u8, host.started[0].id());
    defer gpa.free(id0);
    const id1 = try gpa.dupe(u8, host.started[1].id());
    defer gpa.free(id1);
    const id2 = try gpa.dupe(u8, host.started[2].id());
    defer gpa.free(id2);

    // Middle reviewer (index 1) fails while lower-index member 0 and higher-index member 2 run.
    host.set_child_status(id1, .{
        .id = id1,
        .state = .failed,
        .end_cause = .crash,
        .@"error" = "tests reviewer died",
    });

    // Step 2: verify cancel_plan is ALREADY persisted (.done) in SQLite BEFORE first cancel_child!
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    switch (r2) {
        .done => |outcome| switch (outcome) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.panel_member_failed, b.cause);
                try testing.expect(std.mem.indexOf(u8, b.detail, "tests reviewer died") != null);
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(host.plan_seen_done_before_cancel);
    try testing.expectEqual(@as(u32, 2), host.cancel_calls);
    try testing.expect(host.was_cancelled(id0));
    try testing.expect(host.was_cancelled(id2));

    // Scenario A: simulate crash MID-CANCEL after cancel_plan (n=4) and cancel_member(id0) (n=5)
    // committed, BEFORE cancel_member(id2) (n=6) ran. Crucially, id0 is ALREADY .cancelled!
    try tdb.db.exec(
        "DELETE FROM workflow_step WHERE run = 'yw_0000000000006801' AND n = 6",
    );
    host.set_child_status(id2, .{
        .id = id2,
        .state = .running,
        .status = .none,
    });
    host.cancel_calls = 0;

    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |outcome| switch (outcome) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.panel_member_failed, b.cause);
                try testing.expect(std.mem.indexOf(u8, b.detail, "tests reviewer died") != null);
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    // Only id2 is cancelled; id0 is NOT re-cancelled and never masks id1's blocker!
    try testing.expectEqual(@as(u32, 1), host.cancel_calls);
    try testing.expect(host.was_cancelled(id2));
    try testing.expect(!host.was_cancelled(id0));

    // Scenario B: simulate crash AFTER cancel_child(id0) marked id0 .cancelled in host,
    // BEFORE journal_end on cancel_member(id0) (n=5) committed, and before n=6 ran.
    try tdb.db.exec(
        "UPDATE workflow_step SET state = 'running', result = NULL, ended = 0 " ++
            "WHERE run = 'yw_0000000000006801' AND n = 5",
    );
    try tdb.db.exec(
        "DELETE FROM workflow_step WHERE run = 'yw_0000000000006801' AND n = 6",
    );
    host.set_child_status(id2, .{
        .id = id2,
        .state = .running,
        .status = .none,
    });
    host.cancel_calls = 0;

    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    switch (r4) {
        .done => |outcome| switch (outcome) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.panel_member_failed, b.cause);
                try testing.expect(std.mem.indexOf(u8, b.detail, "tests reviewer died") != null);
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    // lookup_child sees id0 is already .cancelled -> skips duplicate cancel of id0, cancels id2.
    try testing.expectEqual(@as(u32, 1), host.cancel_calls);
    try testing.expect(host.was_cancelled(id2));
    try testing.expect(!host.was_cancelled(id0));

    // Scenario C: simulate crash right AFTER cancel_plan (n=4) committed, BEFORE any cancel ran,
    // even if member 0 later failed with different noise.
    try tdb.db.exec(
        "DELETE FROM workflow_step WHERE run = 'yw_0000000000006801' AND n >= 5",
    );
    host.set_child_status(id0, .{
        .id = id0,
        .state = .running,
        .status = .none,
    });
    host.set_child_status(id2, .{
        .id = id2,
        .state = .running,
        .status = .none,
    });
    host.cancel_calls = 0;

    var r5 = try native.step(gpa, opts);
    defer r5.deinit(gpa);
    switch (r5) {
        .done => |outcome| switch (outcome) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.panel_member_failed, b.cause);
                try testing.expect(std.mem.indexOf(u8, b.detail, "tests reviewer died") != null);
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 2), host.cancel_calls);
    try testing.expect(host.was_cancelled(id0));
    try testing.expect(host.was_cancelled(id2));
}
