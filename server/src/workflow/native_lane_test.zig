//! Tests for the native Zig `lane` workflow (S5): work + route fallback, drift & turn-budget
//! steering, accept + rework budget, project checks, red/green proof, risk classification,
//! read-only `think` review + verdict judging, and crash recovery at every journal checkpoint.

const std = @import("std");
const testing = std.testing;
const branch_ledger = @import("../subagent/branch_ledger.zig");
const red_green = @import("../subagent/red_green.zig");

const run_module = @import("../subagent/run.zig");
const strategy = @import("../subagent/strategy.zig");
const subagents_db = @import("../subagent/db.zig");
const journal = @import("journal.zig");
const native = @import("native.zig");
const runtime = @import("runtime.zig");

const MAX_CHILDREN: usize = 16;
const MAX_STEERS: usize = 16;
const MAX_RESUMES: usize = 8;

const StartedSpec = struct {
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    kind: run_module.TaskKind = .code,
    model_buf: [64]u8 = undefined,
    model_len: usize = 0,
    effort: ?strategy.Effort = null,
    worktree: bool = false,
    base_branch_buf: [64]u8 = undefined,
    base_branch_len: usize = 0,
    handoff_buf: [256]u8 = undefined,
    handoff_len: usize = 0,
    task_buf: [512]u8 = undefined,
    task_len: usize = 0,

    fn id(self: *const StartedSpec) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn model(self: *const StartedSpec) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    fn base_branch(self: *const StartedSpec) []const u8 {
        return self.base_branch_buf[0..self.base_branch_len];
    }

    fn handoff(self: *const StartedSpec) []const u8 {
        return self.handoff_buf[0..self.handoff_len];
    }

    fn task(self: *const StartedSpec) []const u8 {
        return self.task_buf[0..self.task_len];
    }
};

const RecordedSteer = struct {
    recipient: native.SteerRecipient = .subagent,
    kind: native.SteerKind = .drift_level_1,
    target_buf: [64]u8 = undefined,
    target_len: usize = 0,
    subagent_buf: [64]u8 = undefined,
    subagent_len: usize = 0,
    text_buf: [256]u8 = undefined,
    text_len: usize = 0,

    fn target_run(self: *const RecordedSteer) []const u8 {
        return self.target_buf[0..self.target_len];
    }

    fn subagent_run(self: *const RecordedSteer) []const u8 {
        return self.subagent_buf[0..self.subagent_len];
    }

    fn text(self: *const RecordedSteer) []const u8 {
        return self.text_buf[0..self.text_len];
    }
};

const RecordedResume = struct {
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    msg_buf: [256]u8 = undefined,
    msg_len: usize = 0,
    key_buf: [64]u8 = undefined,
    key_len: usize = 0,

    fn id(self: *const RecordedResume) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn message(self: *const RecordedResume) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
};

fn copy_trunc(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

const LaneHost = struct {
    children: [MAX_CHILDREN]runtime.ChildStatus = undefined,
    child_ids: [MAX_CHILDREN][64]u8 = undefined,
    child_id_lens: [MAX_CHILDREN]usize = @splat(0),
    child_count: usize = 0,

    started: [MAX_CHILDREN]StartedSpec = undefined,
    start_calls: u32 = 0,
    lookup_calls: u32 = 0,
    resume_calls: u32 = 0,
    resumes: [MAX_RESUMES]RecordedResume = undefined,
    steer_calls: u32 = 0,
    steers: [MAX_STEERS]RecordedSteer = undefined,
    inspect_calls: u32 = 0,
    check_calls: u32 = 0,
    prove_calls: u32 = 0,
    classify_calls: u32 = 0,
    commit_wip_calls: u32 = 0,

    tree_state: native.TreeState = .{ .branch = "feat/lane-s5", .dirty = false },
    check_results: [4]native.CheckResult = .{ .passed, .passed, .passed, .passed },
    check_result_index: usize = 0,
    proofs: [4]native.RedGreenProof = .{ .{}, .{}, .{}, .{} },
    proof_index: usize = 0,
    risk: native.RiskClassification = .{},
    wip_result: native.WipCommitResult = .{ .committed = .{
        .branch = "feat/lane-wip",
        .head = "wip001",
    } },

    provide_resume: bool = true,
    provide_prove: bool = true,
    provide_risk: bool = true,
    provide_steer: bool = true,
    provide_check: bool = true,

    fn callbacks(self: *LaneHost) native.NativeCallbacks {
        return .{
            .ctx = self,
            .start_child = on_start_child,
            .lookup_child = on_lookup_child,
            .inspect_tree = on_inspect_tree,
            .run_check = if (self.provide_check) on_run_check else null,
            .commit_wip = on_commit_wip,
            .resume_child = if (self.provide_resume) on_resume_child else null,
            .send_steer = if (self.provide_steer) on_send_steer else null,
            .check_red_green = if (self.provide_prove) on_check_red_green else null,
            .classify_risk = if (self.provide_risk) on_classify_risk else null,
        };
    }

    fn find_child_index(self: *LaneHost, id: []const u8) ?usize {
        for (0..self.child_count) |i| {
            if (std.mem.eql(u8, self.child_ids[i][0..self.child_id_lens[i]], id)) {
                return i;
            }
        }
        return null;
    }

    fn set_child_status(self: *LaneHost, id: []const u8, status: runtime.ChildStatus) void {
        const idx = self.find_child_index(id) orelse {
            std.debug.assert(false);
            return;
        };
        var updated = status;
        updated.id = self.child_ids[idx][0..self.child_id_lens[idx]];
        self.children[idx] = updated;
    }

    fn insert_child(self: *LaneHost, id: []const u8, status: runtime.ChildStatus) void {
        const idx = self.child_count;
        self.child_count += 1;
        const len = copy_trunc(&self.child_ids[idx], id);
        self.child_id_lens[idx] = len;
        var copy = status;
        copy.id = self.child_ids[idx][0..len];
        self.children[idx] = copy;
    }

    fn on_start_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        const rec_idx = self.start_calls;
        self.start_calls += 1;

        var rec: StartedSpec = .{
            .kind = spec.kind,
            .effort = spec.effort,
            .worktree = spec.worktree,
        };
        rec.id_len = copy_trunc(&rec.id_buf, spec.id);
        rec.model_len = copy_trunc(&rec.model_buf, spec.model);
        rec.base_branch_len = copy_trunc(&rec.base_branch_buf, spec.base_branch);
        rec.handoff_len = copy_trunc(&rec.handoff_buf, spec.handoff);
        rec.task_len = copy_trunc(&rec.task_buf, spec.task);
        self.started[rec_idx] = rec;

        self.insert_child(spec.id, .{
            .id = spec.id,
            .state = .running,
            .branch = if (spec.worktree) self.tree_state.branch else "",
        });
        return .{ .ok = try arena.dupe(u8, spec.id) };
    }

    fn on_lookup_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        self.lookup_calls += 1;
        const idx = self.find_child_index(id) orelse return null;
        const st = self.children[idx];
        return .{
            .id = try arena.dupe(u8, st.id),
            .state = st.state,
            .result = try arena.dupe(u8, st.result),
            .@"error" = try arena.dupe(u8, st.@"error"),
            .status = st.status,
            .branch = try arena.dupe(u8, st.branch),
            .head = try arena.dupe(u8, st.head),
            .verdict = st.verdict,
            .end_cause = st.end_cause,
            .content_flagged = st.content_flagged,
            .reset_at_ms = st.reset_at_ms,
            .answer = try arena.dupe(u8, st.answer),
            .drift = st.drift,
            .drift_level = st.drift_level,
            .drift_text = try arena.dupe(u8, st.drift_text),
            .turn_count = st.turn_count,
        };
    }

    fn on_resume_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: native.ResumeSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        const rec_idx = self.resume_calls;
        self.resume_calls += 1;

        var rec: RecordedResume = .{};
        rec.id_len = copy_trunc(&rec.id_buf, spec.id);
        rec.msg_len = copy_trunc(&rec.msg_buf, spec.message);
        rec.key_len = copy_trunc(&rec.key_buf, spec.step_key);
        self.resumes[rec_idx] = rec;

        const idx = self.find_child_index(spec.id) orelse return .{ .refused = "unknown run" };
        self.children[idx].state = .running;
        self.children[idx].status = .none;
        self.children[idx].drift = .none;
        self.children[idx].drift_level = 0;
        self.children[idx].drift_text = "";
        self.children[idx].turn_count = 0;
        return .{ .ok = try arena.dupe(u8, spec.id) };
    }

    fn on_send_steer(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        steer: native.SteerMessage,
    ) runtime.CallbackError!void {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        const idx = self.steer_calls;
        self.steer_calls += 1;
        var rec: RecordedSteer = .{
            .recipient = steer.recipient,
            .kind = steer.kind,
        };
        rec.target_len = copy_trunc(&rec.target_buf, steer.target_run);
        rec.subagent_len = copy_trunc(&rec.subagent_buf, steer.subagent_run);
        rec.text_len = copy_trunc(&rec.text_buf, steer.text);
        self.steers[idx] = rec;
    }

    fn on_inspect_tree(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.TreeState {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        self.inspect_calls += 1;
        return .{
            .branch = try arena.dupe(u8, self.tree_state.branch),
            .dirty = self.tree_state.dirty,
        };
    }

    fn on_run_check(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        self.check_calls += 1;
        const idx = @min(self.check_result_index, self.check_results.len - 1);
        self.check_result_index += 1;
        return switch (self.check_results[idx]) {
            .passed => .passed,
            .missing_config => .missing_config,
            .failed => |f| .{ .failed = .{
                .exit_code = f.exit_code,
                .output = try arena.dupe(u8, f.output),
            } },
        };
    }

    fn on_check_red_green(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RedGreenProof {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        self.prove_calls += 1;
        const idx = @min(self.proof_index, self.proofs.len - 1);
        self.proof_index += 1;
        return self.proofs[idx];
    }

    fn on_classify_risk(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RiskClassification {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        self.classify_calls += 1;
        return self.risk;
    }

    fn on_commit_wip(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.WipCommitResult {
        const self: *LaneHost = @ptrCast(@alignCast(ctx));
        self.commit_wip_calls += 1;
        return switch (self.wip_result) {
            .committed => |c| .{ .committed = .{
                .branch = try arena.dupe(u8, c.branch),
                .head = try arena.dupe(u8, c.head),
            } },
            .clean => |c| .{ .clean = .{
                .branch = try arena.dupe(u8, c.branch),
                .head = try arena.dupe(u8, c.head),
            } },
            .failed => |why| .{ .failed = try arena.dupe(u8, why) },
        };
    }
};

const VERIFIED_EVIDENCE = [_]red_green.Evidence{.{
    .@"test" = "workflow.fix_repro",
    .verdict = .verified,
    .how = .history,
    .detail = "red at base, green at head",
}};

const NOT_RED_EVIDENCE = [_]red_green.Evidence{.{
    .@"test" = "workflow.fix_repro",
    .verdict = .not_red_at_base,
    .how = .history,
    .detail = "passed before fix",
}};

const DELETED_TEST_REASONS = [_][]const u8{
    "deleted test: server/src/workflow/native_lane_test.zig",
};
const POLICY_CREDENTIAL_REASONS = [_][]const u8{"security: server/src/policy/credentials.zig"};

const EXEC_ROUTES = [_]strategy.RouteEntry{
    .{ .model = "mock/exec-primary", .effort = .medium },
    .{ .model = "mock/exec-backup", .effort = .medium },
};

const THINK_ROUTES = [_]strategy.RouteEntry{
    .{ .model = "mock/think-primary", .effort = .high },
    .{ .model = "mock/think-backup", .effort = .high },
};

const TEST_ROUTE_TABLE: strategy.RouteTable = .{
    .exec = &EXEC_ROUTES,
    .think = &THINK_ROUTES,
};

test "native workflow: lane pure helpers cover DriftLevel, turn budget, red/green, and risk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(native.DriftLevel.none, native.DriftLevel.from_status(.none, 1));
    try testing.expectEqual(native.DriftLevel.none, native.DriftLevel.from_status(.idle, 0));
    try testing.expectEqual(native.DriftLevel.level_1, native.DriftLevel.from_status(.idle, 1));
    try testing.expectEqual(native.DriftLevel.level_2, native.DriftLevel.from_status(.reread, 2));
    try testing.expectEqual(
        native.DriftLevel.level_2,
        native.DriftLevel.from_status(.off_brief, 4),
    );

    try testing.expect(!native.should_warn_turn_budget(25, 0));
    try testing.expect(!native.should_warn_turn_budget(19, 25));
    try testing.expect(native.should_warn_turn_budget(20, 25));
    try testing.expect(native.should_warn_turn_budget(25, 25));
    try testing.expect(!native.should_warn_turn_budget(7, 10));
    try testing.expect(native.should_warn_turn_budget(8, 10));

    // fix requires verified red/green; not_checked_reason is never enough for fix.
    try testing.expect((try native.evaluate_red_green(arena, .fix, .{})) == .missing);
    try testing.expect((try native.evaluate_red_green(arena, .fix, .{
        .not_checked_reason = "skipped",
    })) == .missing);
    try testing.expect((try native.evaluate_red_green(arena, .fix, .{
        .evidence = &NOT_RED_EVIDENCE,
    })) == .missing);
    try testing.expect((try native.evaluate_red_green(arena, .fix, .{
        .evidence = &VERIFIED_EVIDENCE,
    })) == .verified);

    // code accepts verified tests or explicit not_checked_reason, rejects missing or failed.
    try testing.expect((try native.evaluate_red_green(arena, .code, .{})) == .missing);
    try testing.expect((try native.evaluate_red_green(arena, .code, .{
        .not_checked_reason = "no behavior change",
    })) == .verified);
    try testing.expect((try native.evaluate_red_green(arena, .code, .{
        .evidence = &NOT_RED_EVIDENCE,
        .not_checked_reason = "ignored when named test failed",
    })) == .missing);
    try testing.expect((try native.evaluate_red_green(arena, .code, .{
        .evidence = &VERIFIED_EVIDENCE,
    })) == .verified);

    const safe = (native.RiskClassification{}).evaluate();
    try testing.expectEqual(@as(usize, 0), safe.len);

    const deleted = (native.RiskClassification{
        .reasons = &DELETED_TEST_REASONS,
    }).evaluate();
    try testing.expect(deleted.len > 0);
    try testing.expect(std.mem.indexOf(u8, deleted[0], "deleted test") != null);

    const security = (native.RiskClassification{
        .reasons = &POLICY_CREDENTIAL_REASONS,
    }).evaluate();
    try testing.expect(security.len > 0);
    try testing.expect(std.mem.indexOf(u8, security[0], "security") != null);
}

test "native workflow: lane fix without verified red/green blocks missing_red_green" {
    const gpa = testing.allocator;

    // Subcase A: rework_max = 1 reworks once, still missing proof -> blocked missing_red_green.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        const owner = "yw_0000000000005001";

        var host: LaneHost = .{
            .proofs = .{
                .{ .evidence = &NOT_RED_EVIDENCE },
                .{},
                .{},
                .{},
            },
            .risk = .{},
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .lane,
            .task = "fix parser bug",
            .kind = .fix,
            .route_table = TEST_ROUTE_TABLE,
            .now_ms = 50_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);
        const subagent_id = try gpa.dupe(u8, r1.wait.arg);
        defer gpa.free(subagent_id);

        // Cycle 0 passes work + checks, fails prove -> resumes same subagent once.
        host.set_child_status(subagent_id, .{
            .id = subagent_id,
            .state = .done,
            .status = .pass,
            .result = "fixed parser",
            .branch = "feat/lane-s5",
            .head = "tip001",
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        try testing.expect(r2 == .wait);
        try testing.expectEqualStrings(subagent_id, r2.wait.arg);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.resume_calls);
        try testing.expectEqualStrings(subagent_id, host.resumes[0].id());

        // Cycle 1 still lacks verified proof -> blocked missing_red_green, never ready.
        host.set_child_status(subagent_id, .{
            .id = subagent_id,
            .state = .done,
            .status = .pass,
            .result = "still no red/green",
            .branch = "feat/lane-s5",
            .head = "tip002",
        });
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |o| {
                try testing.expectEqual(native.LaneOutcome.blocked, native.lane_outcome(o));
                switch (o) {
                    .blocked => |b| try testing.expectEqual(
                        native.BlockCause.missing_red_green,
                        b.cause,
                    ),
                    .passed, .reviewed => return error.TestUnexpectedResult,
                }
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.resume_calls);
        try testing.expectEqual(@as(u32, 2), host.prove_calls);
        try testing.expectEqual(@as(u32, 0), host.classify_calls);
    }

    // Subcase B: fix with check_red_green == null never ends ready.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        const owner = "yw_0000000000005002";

        var host: LaneHost = .{
            .provide_prove = false,
            .risk = .{},
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .lane,
            .task = "fix without prover",
            .kind = .fix,
            .rework_max = 0,
            .route_table = TEST_ROUTE_TABLE,
            .now_ms = 51_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const subagent_id = try gpa.dupe(u8, r1.wait.arg);
        defer gpa.free(subagent_id);

        host.set_child_status(subagent_id, .{
            .id = subagent_id,
            .state = .done,
            .status = .pass,
            .result = "claimed fixed",
            .branch = "feat/lane-s5",
            .head = "tip003",
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(
                    native.BlockCause.missing_red_green,
                    b.cause,
                ),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "native workflow: lane verified fix non-risky diff runs reviewer before ready" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005003";

    var host: LaneHost = .{
        .proofs = .{ .{ .evidence = &VERIFIED_EVIDENCE }, .{}, .{}, .{} },
        .risk = .{},
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane,
        .task = "fix race bug",
        .kind = .fix,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 52_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqualStrings("mock/exec-primary", host.started[0].model());
    try testing.expectEqual(@as(?strategy.Effort, .medium), host.started[0].effort);
    try testing.expect(host.started[0].worktree);

    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);

    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "race fixed",
        .branch = "feat/lane-s5",
        .head = "cafe1234",
    });

    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    // Independent reviewer always runs on lane code/fix diffs even when non-risky.
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);
    try testing.expect(!host.started[1].worktree);

    const reviewer_id = try gpa.dupe(u8, r2.wait.arg);
    defer gpa.free(reviewer_id);
    host.set_child_status(reviewer_id, .{
        .id = reviewer_id,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "looks good",
    });

    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |o| {
            try testing.expectEqual(native.LaneOutcome.ready, native.lane_outcome(o));
            switch (o) {
                .passed => |summary| {
                    try testing.expect(std.mem.indexOf(u8, summary, "ready") != null);
                    try testing.expect(std.mem.indexOf(u8, summary, "cafe1234") != null);
                },
                .blocked, .reviewed => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 0), host.resume_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.prove_calls);
    try testing.expectEqual(@as(u32, 1), host.classify_calls);

    // Post-completion replay invokes zero additional callbacks and returns identical outcome.
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    try testing.expect(r4 == .done and r4.done == .passed);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.prove_calls);
    try testing.expectEqual(@as(u32, 1), host.classify_calls);
}

test "native workflow: lane code allows explicit not_checked reason when no named tests exist" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005004";

    var host: LaneHost = .{
        .proofs = .{ .{ .not_checked_reason = "doc comment refactor only" }, .{}, .{}, .{} },
        .risk = .{},
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane,
        .task = "tidy doc comments",
        .kind = .code,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 53_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);

    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "comments updated",
        .branch = "feat/lane-s5",
        .head = "doc777",
    });

    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);

    const reviewer_id = try gpa.dupe(u8, r2.wait.arg);
    defer gpa.free(reviewer_id);
    host.set_child_status(reviewer_id, .{
        .id = reviewer_id,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "comments approved",
    });

    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expect(std.mem.indexOf(u8, summary, "doc777") != null),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 2), host.start_calls);
}

test "native workflow: lane risky deleted test starts think reviewer and approves" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005005";

    var host: LaneHost = .{
        .proofs = .{ .{ .evidence = &VERIFIED_EVIDENCE }, .{}, .{}, .{} },
        .risk = .{ .reasons = &DELETED_TEST_REASONS },
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane,
        .task = "refactor lane tests",
        .kind = .code,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 54_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);

    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "refactored tests",
        .branch = "feat/lane-s5",
        .head = "deadbeef01",
    });

    // Risky diff triggers read-only reviewer on `think` route.
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);
    try testing.expect(!host.started[1].worktree);
    try testing.expectEqualStrings("mock/think-primary", host.started[1].model());
    try testing.expectEqual(@as(?strategy.Effort, .high), host.started[1].effort);
    try testing.expect(std.mem.indexOf(u8, host.started[1].task(), "deadbeef01") != null);
    try testing.expect(std.mem.indexOf(u8, host.started[1].task(), "deleted test") != null);

    const reviewer_id = try gpa.dupe(u8, r2.wait.arg);
    defer gpa.free(reviewer_id);
    try testing.expect(!std.mem.eql(u8, subagent_id, reviewer_id));

    host.set_child_status(reviewer_id, .{
        .id = reviewer_id,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "test move is safe",
    });

    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expect(
                std.mem.indexOf(u8, summary, "deadbeef01") != null,
            ),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 2), host.start_calls);
}

test "native workflow: lane design always runs reviewer even on non-risky diff" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005006";

    var host: LaneHost = .{
        .risk = .{},
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane,
        .task = "write architecture note",
        .kind = .design,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 55_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);

    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "design written",
        .branch = "feat/design-note",
        .head = "des001",
    });

    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);
    try testing.expect(!host.started[1].worktree);

    const reviewer_id = try gpa.dupe(u8, r2.wait.arg);
    defer gpa.free(reviewer_id);
    host.set_child_status(reviewer_id, .{
        .id = reviewer_id,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "looks good",
    });

    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    try testing.expect(r3 == .done and r3.done == .passed);
}

test "native workflow: lane reviewer changes resumes same subagent then re-checks and approves" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005007";

    var host: LaneHost = .{
        .proofs = .{
            .{ .evidence = &VERIFIED_EVIDENCE },
            .{ .evidence = &VERIFIED_EVIDENCE },
            .{},
            .{},
        },
        .risk = .{ .reasons = &POLICY_CREDENTIAL_REASONS },
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane,
        .task = "tighten credential validation",
        .kind = .fix,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 56_000,
        .callbacks = host.callbacks(),
    };

    // Start subagent.
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);

    // Subagent finishes cycle 0 -> risky diff starts reviewer 1.
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "v1 credential fix",
        .branch = "feat/lane-s5",
        .head = "tip_v1",
    });
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    const rev1_id = try gpa.dupe(u8, r2.wait.arg);
    defer gpa.free(rev1_id);
    try testing.expectEqual(@as(u32, 2), host.start_calls);

    // Reviewer 1 requests changes -> resumes THE SAME coding subagent (rework 1).
    host.set_child_status(rev1_id, .{
        .id = rev1_id,
        .state = .done,
        .status = .pass,
        .verdict = .changes,
        .result = "missing bounds check on token length",
    });
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    try testing.expect(r3 == .wait);
    try testing.expectEqualStrings(subagent_id, r3.wait.arg);
    try testing.expectEqual(@as(u32, 1), host.resume_calls);
    try testing.expectEqualStrings(subagent_id, host.resumes[0].id());
    try testing.expect(
        std.mem.indexOf(u8, host.resumes[0].message(), "missing bounds check") != null,
    );
    try testing.expectEqual(@as(u32, 2), host.start_calls);

    // Resumed subagent finishes cycle 1 -> re-runs check, prove, classify, starts reviewer 2.
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "v2 with bounds check",
        .branch = "feat/lane-s5",
        .head = "tip_v2",
    });
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    try testing.expect(r4 == .wait);
    try testing.expectEqual(@as(u32, 3), host.start_calls);
    try testing.expectEqual(@as(u32, 2), host.check_calls);
    try testing.expectEqual(@as(u32, 2), host.prove_calls);
    try testing.expectEqual(@as(u32, 2), host.classify_calls);
    const rev2_id = try gpa.dupe(u8, r4.wait.arg);
    defer gpa.free(rev2_id);

    // Reviewer 2 approves -> ready naming tip_v2!
    host.set_child_status(rev2_id, .{
        .id = rev2_id,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "approved",
    });
    var r5 = try native.step(gpa, opts);
    defer r5.deinit(gpa);
    switch (r5) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expect(std.mem.indexOf(u8, summary, "tip_v2") != null),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
}

test "native workflow: lane reviewer changes without budget left or reviewer failure ends blocked" {
    const gpa = testing.allocator;

    // Subcase A: reviewer requests changes with rework_max = 0 -> blocked review_changes_requested.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        const owner = "yw_0000000000005008";

        var host: LaneHost = .{
            .proofs = .{ .{ .evidence = &VERIFIED_EVIDENCE }, .{}, .{}, .{} },
            .risk = .{ .reasons = &DELETED_TEST_REASONS },
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .lane,
            .task = "change test",
            .kind = .fix,
            .rework_max = 0,
            .route_table = TEST_ROUTE_TABLE,
            .now_ms = 57_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const w1 = try gpa.dupe(u8, r1.wait.arg);
        defer gpa.free(w1);
        host.set_child_status(w1, .{
            .id = w1,
            .state = .done,
            .status = .pass,
            .branch = "feat/lane-s5",
            .head = "tip_r1",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        const rev1 = try gpa.dupe(u8, r2.wait.arg);
        defer gpa.free(rev1);
        host.set_child_status(rev1, .{
            .id = rev1,
            .state = .done,
            .status = .pass,
            .verdict = .changes,
            .result = "do not delete regression test",
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(
                    native.BlockCause.review_changes_requested,
                    b.cause,
                ),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.resume_calls);
    }

    // Subcase B: reviewer crashes (state = .failed) -> blocked review_failed.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        const owner = "yw_0000000000005009";

        var host: LaneHost = .{
            .proofs = .{ .{ .evidence = &VERIFIED_EVIDENCE }, .{}, .{}, .{} },
            .risk = .{ .reasons = &DELETED_TEST_REASONS },
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .lane,
            .task = "change test",
            .kind = .fix,
            .route_table = TEST_ROUTE_TABLE,
            .now_ms = 58_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const w1 = try gpa.dupe(u8, r1.wait.arg);
        defer gpa.free(w1);
        host.set_child_status(w1, .{
            .id = w1,
            .state = .done,
            .status = .pass,
            .branch = "feat/lane-s5",
            .head = "tip_r2",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        const rev1 = try gpa.dupe(u8, r2.wait.arg);
        defer gpa.free(rev1);
        host.set_child_status(rev1, .{
            .id = rev1,
            .state = .failed,
            .@"error" = "reviewer crashed",
            .end_cause = .crash,
        });

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.review_failed, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "native workflow: lane issues twice and check fail twice rework once then block" {
    const gpa = testing.allocator;

    // Subcase A: subagent reports `issues` twice -> 1 same-run resume, then rework_exhausted.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        const owner = "yw_0000000000005010";

        var host: LaneHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .lane,
            .task = "implement feature",
            .kind = .code,
            .route_table = TEST_ROUTE_TABLE,
            .now_ms = 59_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const subagent_id = try gpa.dupe(u8, r1.wait.arg);
        defer gpa.free(subagent_id);

        host.set_child_status(subagent_id, .{
            .id = subagent_id,
            .state = .done,
            .status = .issues,
            .result = "unit test A failed",
            .branch = "feat/lane-s5",
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        try testing.expect(r2 == .wait);
        try testing.expectEqualStrings(subagent_id, r2.wait.arg);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.resume_calls);
        try testing.expectEqualStrings(subagent_id, host.resumes[0].id());

        host.set_child_status(subagent_id, .{
            .id = subagent_id,
            .state = .done,
            .status = .issues,
            .result = "unit test A still fails",
            .branch = "feat/lane-s5",
        });
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(
                    native.BlockCause.rework_exhausted,
                    b.cause,
                ),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.resume_calls);
    }

    // Subcase B: check fails twice -> 1 same-run resume with output, then blocked check_failed.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        const owner = "yw_0000000000005011";

        var host: LaneHost = .{
            .check_results = .{
                .{ .failed = .{ .exit_code = 1, .output = "compile error in foo.zig" } },
                .{ .failed = .{ .exit_code = 1, .output = "still failing in foo.zig" } },
                .passed,
                .passed,
            },
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .lane,
            .task = "implement feature",
            .kind = .code,
            .route_table = TEST_ROUTE_TABLE,
            .now_ms = 60_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const subagent_id = try gpa.dupe(u8, r1.wait.arg);
        defer gpa.free(subagent_id);

        host.set_child_status(subagent_id, .{
            .id = subagent_id,
            .state = .done,
            .status = .pass,
            .result = "done attempt 1",
            .branch = "feat/lane-s5",
            .head = "chk1",
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        try testing.expect(r2 == .wait);
        try testing.expectEqualStrings(subagent_id, r2.wait.arg);
        try testing.expectEqual(@as(u32, 1), host.resume_calls);
        try testing.expect(std.mem.indexOf(u8, host.resumes[0].message(), "compile error") != null);

        host.set_child_status(subagent_id, .{
            .id = subagent_id,
            .state = .done,
            .status = .pass,
            .result = "done attempt 2",
            .branch = "feat/lane-s5",
            .head = "chk2",
        });
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.check_failed, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.resume_calls);
        try testing.expectEqual(@as(u32, 2), host.check_calls);
    }

    // Subcase C: dirty tree, main branch, and missing checks block without rework.
    const ImmediateCase = struct {
        owner: []const u8,
        tree: native.TreeState,
        provide_check: bool,
        expected: native.BlockCause,
    };
    const cases = [_]ImmediateCase{
        .{
            .owner = "yw_0000000000005012",
            .tree = .{ .branch = "feat/lane-s5", .dirty = true },
            .provide_check = true,
            .expected = .dirty_tree,
        },
        .{
            .owner = "yw_0000000000005013",
            .tree = .{ .branch = "main", .dirty = false },
            .provide_check = true,
            .expected = .main_branch,
        },
        .{
            .owner = "yw_0000000000005014",
            .tree = .{ .branch = "feat/lane-s5", .dirty = false },
            .provide_check = false,
            .expected = .no_checks,
        },
    };
    for (cases) |tc| {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        var host: LaneHost = .{
            .tree_state = tc.tree,
            .provide_check = tc.provide_check,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = tc.owner,
            .workflow = .lane,
            .task = "check guard",
            .kind = .code,
            .route_table = TEST_ROUTE_TABLE,
            .now_ms = 61_000,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const w = try gpa.dupe(u8, r1.wait.arg);
        defer gpa.free(w);
        host.set_child_status(w, .{
            .id = w,
            .state = .done,
            .status = .pass,
            .branch = tc.tree.branch,
            .head = "h1",
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(tc.expected, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.resume_calls);
    }
}

test "native workflow: lane drift level 1, level 2, and turn budget send once" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005015";
    const parent_id = "yw_parent_000000001";

    var host: LaneHost = .{
        .proofs = .{ .{ .evidence = &VERIFIED_EVIDENCE }, .{}, .{}, .{} },
        .risk = .{},
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .parent = parent_id,
        .workflow = .lane,
        .task = "fix subtle bug",
        .kind = .fix,
        .turn_budget = 25,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 62_000,
        .callbacks = host.callbacks(),
    };

    // Replay 1: subagent running cleanly (no drift, turn 5/25) -> 0 steers.
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    try testing.expectEqual(@as(u32, 0), host.steer_calls);
    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);

    // Replay 2: drift level 1 -> sends 1 steer mail to subagent.
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .running,
        .branch = "feat/lane-s5",
        .drift = .reread,
        .drift_level = 1,
        .drift_text = "rereading same file",
        .turn_count = 10,
    });
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(@as(u32, 1), host.steer_calls);
    try testing.expectEqual(native.SteerRecipient.subagent, host.steers[0].recipient);
    try testing.expectEqual(native.SteerKind.drift_level_1, host.steers[0].kind);
    try testing.expectEqualStrings(subagent_id, host.steers[0].target_run());

    // Replay 3: same drift level 1 -> NOT sent again!
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    try testing.expect(r3 == .wait);
    try testing.expectEqual(@as(u32, 1), host.steer_calls);

    // Replay 4: turn budget reaches 20/25 (80%) -> sends 1 wrap-up steer mail to subagent.
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .running,
        .branch = "feat/lane-s5",
        .drift = .reread,
        .drift_level = 1,
        .turn_count = 20,
    });
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    try testing.expect(r4 == .wait);
    try testing.expectEqual(@as(u32, 2), host.steer_calls);
    try testing.expectEqual(native.SteerRecipient.subagent, host.steers[1].recipient);
    try testing.expectEqual(native.SteerKind.turn_budget, host.steers[1].kind);
    try testing.expectEqualStrings(subagent_id, host.steers[1].target_run());

    // Replay 5: turn count 22/25 -> turn budget steer NOT repeated!
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .running,
        .branch = "feat/lane-s5",
        .drift = .reread,
        .drift_level = 1,
        .turn_count = 22,
    });
    var r5 = try native.step(gpa, opts);
    defer r5.deinit(gpa);
    try testing.expect(r5 == .wait);
    try testing.expectEqual(@as(u32, 2), host.steer_calls);

    // Replay 6: drift escalates to level 2 -> sends 1 parent notice!
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .running,
        .branch = "feat/lane-s5",
        .drift = .off_brief,
        .drift_level = 2,
        .drift_text = "editing unrelated module",
        .turn_count = 23,
    });
    var r6 = try native.step(gpa, opts);
    defer r6.deinit(gpa);
    try testing.expect(r6 == .wait);
    try testing.expectEqual(@as(u32, 3), host.steer_calls);
    try testing.expectEqual(native.SteerRecipient.parent, host.steers[2].recipient);
    try testing.expectEqual(native.SteerKind.drift_level_2, host.steers[2].kind);
    try testing.expectEqualStrings(parent_id, host.steers[2].target_run());
    try testing.expectEqualStrings(subagent_id, host.steers[2].subagent_run());

    // Replay 7: drift level 2 repeated -> parent notice NOT sent again!
    var r7 = try native.step(gpa, opts);
    defer r7.deinit(gpa);
    try testing.expect(r7 == .wait);
    try testing.expectEqual(@as(u32, 3), host.steer_calls);

    // Replay 8: subagent finishes pass -> advances cleanly past all 3 steer rows without
    // divergence!
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "bug fixed after steer",
        .branch = "feat/lane-s5",
        .head = "steer99",
    });
    var r8 = try native.step(gpa, opts);
    defer r8.deinit(gpa);
    try testing.expect(r8 == .wait);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);

    const reviewer_id = try gpa.dupe(u8, r8.wait.arg);
    defer gpa.free(reviewer_id);
    host.set_child_status(reviewer_id, .{
        .id = reviewer_id,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "looks good after steer",
    });

    var r9 = try native.step(gpa, opts);
    defer r9.deinit(gpa);
    switch (r9) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expect(
                std.mem.indexOf(u8, summary, "steer99") != null,
            ),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 3), host.steer_calls);

    // Replay 10: full post-completion replay skips steer rows and converges with 0 new callbacks.
    var r10 = try native.step(gpa, opts);
    defer r10.deinit(gpa);
    try testing.expect(r10 == .done and r10.done == .passed);
    try testing.expectEqual(@as(u32, 3), host.steer_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.prove_calls);
    try testing.expectEqual(@as(u32, 1), host.classify_calls);
}

test "native workflow: lane work and review support S4 route fallback on quota" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005016";

    var host: LaneHost = .{
        .proofs = .{ .{ .evidence = &VERIFIED_EVIDENCE }, .{}, .{}, .{} },
        .risk = .{ .reasons = &DELETED_TEST_REASONS },
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane,
        .task = "fix with quota fallback",
        .kind = .fix,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 63_000,
        .callbacks = host.callbacks(),
    };

    // Route 0 exec hits quota -> commits WIP and starts new run on route 1 exec (never resume).
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const exec1 = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(exec1);
    try testing.expectEqualStrings("mock/exec-primary", host.started[0].model());

    host.set_child_status(exec1, .{
        .id = exec1,
        .state = .failed,
        .end_cause = .quota,
        .branch = "feat/lane-s5",
        .answer = "partial work on step 1",
    });
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 0), host.resume_calls);
    try testing.expectEqualStrings("mock/exec-backup", host.started[1].model());
    try testing.expectEqualStrings("feat/lane-wip", host.started[1].base_branch());
    try testing.expectEqualStrings("partial work on step 1", host.started[1].handoff());
    const exec2 = try gpa.dupe(u8, r2.wait.arg);
    defer gpa.free(exec2);

    // Route 1 exec succeeds -> risky diff starts reviewer on think route 0.
    host.set_child_status(exec2, .{
        .id = exec2,
        .state = .done,
        .status = .pass,
        .result = "completed on backup",
        .branch = "feat/lane-wip",
        .head = "fb_tip",
    });
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    try testing.expect(r3 == .wait);
    try testing.expectEqual(@as(u32, 3), host.start_calls);
    try testing.expectEqualStrings("mock/think-primary", host.started[2].model());
    try testing.expect(!host.started[2].worktree);
    const rev1 = try gpa.dupe(u8, r3.wait.arg);
    defer gpa.free(rev1);

    // Think route 0 hits quota -> falls back to think route 1 WITHOUT any extra commit_wip!
    host.set_child_status(rev1, .{
        .id = rev1,
        .state = .failed,
        .end_cause = .quota,
    });
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    try testing.expect(r4 == .wait);
    try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
    try testing.expectEqual(@as(u32, 4), host.start_calls);
    try testing.expectEqualStrings("mock/think-backup", host.started[3].model());
    try testing.expect(!host.started[3].worktree);
    const rev2 = try gpa.dupe(u8, r4.wait.arg);
    defer gpa.free(rev2);

    // Think route 1 approves -> ready naming fb_tip!
    host.set_child_status(rev2, .{
        .id = rev2,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
    });
    var r5 = try native.step(gpa, opts);
    defer r5.deinit(gpa);
    switch (r5) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expect(std.mem.indexOf(u8, summary, "fb_tip") != null),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
}

test "native workflow: lane crash recovery at every checkpoint converges cleanly" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000005017";

    var host: LaneHost = .{
        .check_results = .{
            .{ .failed = .{ .exit_code = 1, .output = "lint fail" } },
            .passed,
            .passed,
            .passed,
        },
        .proofs = .{
            .{ .evidence = &VERIFIED_EVIDENCE },
            .{ .evidence = &VERIFIED_EVIDENCE },
            .{},
            .{},
        },
        .risk = .{ .reasons = &DELETED_TEST_REASONS },
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane,
        .task = "crash recovery lane",
        .kind = .fix,
        .route_table = TEST_ROUTE_TABLE,
        .now_ms = 64_000,
        .callbacks = host.callbacks(),
    };

    // 1. Start work, then simulate crash between start_child and journal_child.
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);
    try testing.expectEqual(@as(u32, 1), host.start_calls);

    try tdb.db.exec("UPDATE workflow_step SET child = '' WHERE n = 1");
    var r1_rec = try native.step(gpa, opts);
    defer r1_rec.deinit(gpa);
    try testing.expect(r1_rec == .wait);
    try testing.expectEqualStrings(subagent_id, r1_rec.wait.arg);
    // Must NOT call start_child a second time after crash recovery!
    try testing.expectEqual(@as(u32, 1), host.start_calls);

    // 2. Trigger drift level 1 steer; later replays must not re-send it.
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .running,
        .branch = "feat/lane-s5",
        .drift = .idle,
        .drift_level = 1,
    });
    var r_steer = try native.step(gpa, opts);
    defer r_steer.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), host.steer_calls);

    // 3. Complete subagent cycle 0 -> check fails -> rework resumes SAME subagent.
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "v1",
        .branch = "feat/lane-s5",
        .head = "crash_v1",
    });
    var r_rework = try native.step(gpa, opts);
    defer r_rework.deinit(gpa);
    try testing.expect(r_rework == .wait);
    try testing.expectEqualStrings(subagent_id, r_rework.wait.arg);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.resume_calls);

    // Simulate crash between `resume_child` and `journal_child` on the rework step!
    try tdb.db.exec("UPDATE workflow_step SET child = '' WHERE verb = 'rework'");
    var r_rework_rec = try native.step(gpa, opts);
    defer r_rework_rec.deinit(gpa);
    try testing.expect(r_rework_rec == .wait);
    try testing.expectEqualStrings(subagent_id, r_rework_rec.wait.arg);
    // Must NOT call resume_child a second time while subagent is already live!
    try testing.expectEqual(@as(u32, 1), host.resume_calls);
    // Must NOT re-run cycle 0 check or drift steer!
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.steer_calls);

    // 4. Reworked subagent passes -> cycle 1 check/prove/classify pass -> starts review.
    host.set_child_status(subagent_id, .{
        .id = subagent_id,
        .state = .done,
        .status = .pass,
        .result = "v2 fixed",
        .branch = "feat/lane-s5",
        .head = "crash_v2",
    });
    var r_rev = try native.step(gpa, opts);
    defer r_rev.deinit(gpa);
    try testing.expect(r_rev == .wait);
    const rev_id = try gpa.dupe(u8, r_rev.wait.arg);
    defer gpa.free(rev_id);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 2), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.prove_calls);
    try testing.expectEqual(@as(u32, 1), host.classify_calls);

    // Simulate crash between review `start_child` and `journal_child`!
    try tdb.db.exec("UPDATE workflow_step SET child = '' WHERE verb = 'review'");
    var r_rev_rec = try native.step(gpa, opts);
    defer r_rev_rec.deinit(gpa);
    try testing.expect(r_rev_rec == .wait);
    try testing.expectEqualStrings(rev_id, r_rev_rec.wait.arg);
    // Must NOT start a duplicate reviewer or re-run earlier steps!
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 2), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.prove_calls);
    try testing.expectEqual(@as(u32, 1), host.classify_calls);

    // 5. Complete reviewer with approve -> ready naming crash_v2!
    host.set_child_status(rev_id, .{
        .id = rev_id,
        .state = .done,
        .status = .pass,
        .verdict = .approve,
    });
    var r_done = try native.step(gpa, opts);
    defer r_done.deinit(gpa);
    switch (r_done) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expect(
                std.mem.indexOf(u8, summary, "crash_v2") != null,
            ),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // 6. Final replay after completion: zero additional callbacks, identical terminal result.
    var r_replay = try native.step(gpa, opts);
    defer r_replay.deinit(gpa);
    try testing.expect(r_replay == .done and r_replay.done == .passed);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.resume_calls);
    try testing.expectEqual(@as(u32, 1), host.steer_calls);
    try testing.expectEqual(@as(u32, 2), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.prove_calls);
    try testing.expectEqual(@as(u32, 1), host.classify_calls);

    // Verify journal rows are all terminal.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const rows = try journal.journal_load(tdb.db, arena_state.allocator(), owner);
    try testing.expectEqual(@as(usize, 8), rows.len);
    for (rows) |row| {
        try testing.expectEqual(journal.State.done, row.state);
    }
}
