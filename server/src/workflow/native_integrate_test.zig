//! Tests for the native Zig `integrate` and `lane_merge` workflows (S8): merge of frozen tips,
//! fast checks, approval of the exact SHA, compare-and-swap fast-forward of `main`, gate after
//! the merge, `green/<sha>` tag or one `fix` lane on route `urgent`, the D1 delegation stop at
//! `ready`, and crash recovery at the integration journal commits.

const std = @import("std");
const testing = std.testing;
const red_green = @import("../subagent/red_green.zig");

const run_module = @import("../subagent/run.zig");
const strategy = @import("../subagent/strategy.zig");
const subagents_db = @import("../subagent/db.zig");
const journal = @import("journal.zig");
const native = @import("native.zig");
const runtime = @import("runtime.zig");

const MAX_CHILDREN: usize = 8;
const APPROVAL_CALL_ID: i64 = 7001;
const CANDIDATE = "cand111";
const MAIN_START = "main000";

fn copy_trunc(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

const Text = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn set(self: *Text, value: []const u8) void {
        self.len = copy_trunc(&self.buf, value);
    }

    fn get(self: *const Text) []const u8 {
        return self.buf[0..self.len];
    }
};

const StartedSpec = struct {
    id: Text = .{},
    kind: run_module.TaskKind = .code,
    model: Text = .{},
    effort: ?strategy.Effort = null,
    worktree: bool = false,
    base_branch: Text = .{},
};

const IntegrateHost = struct {
    children: [MAX_CHILDREN]runtime.ChildStatus = undefined,
    child_ids: [MAX_CHILDREN]Text = undefined,
    child_count: usize = 0,
    started: [MAX_CHILDREN]StartedSpec = undefined,
    start_calls: u32 = 0,
    resume_calls: u32 = 0,
    commit_wip_calls: u32 = 0,
    check_calls: u32 = 0,
    prove_calls: u32 = 0,
    classify_calls: u32 = 0,

    main: Text = .{},
    merge_calls: u32 = 0,
    merged_tip_count: usize = 0,
    merged_heads: [2]Text = .{ .{}, .{} },
    merged_branches: [2]Text = .{ .{}, .{} },
    fast_check_calls: u32 = 0,
    approval_calls: u32 = 0,
    approval_request_ids: [2]Text = .{ .{}, .{} },
    approval_candidate: Text = .{},
    approval_reply: ?native.ApprovalReply = null,
    lookup_fails: bool = false,
    update_calls: u32 = 0,
    update_expected_old: Text = .{},
    gate_calls: u32 = 0,
    gate_sha: Text = .{},
    gate_result: native.GateResult = .green,
    tag_calls: u32 = 0,
    tag: Text = .{},

    proof: native.RedGreenProof = .{ .evidence = &VERIFIED_EVIDENCE },
    risk: native.RiskClassification = .{},
    tree_branch: []const u8 = "feat/lane-s8",

    fn init() IntegrateHost {
        var host: IntegrateHost = .{};
        host.main.set(MAIN_START);
        return host;
    }

    fn callbacks(self: *IntegrateHost) native.NativeCallbacks {
        return .{
            .ctx = self,
            .start_child = on_start_child,
            .lookup_child = on_lookup_child,
            .inspect_tree = on_inspect_tree,
            .run_check = on_run_check,
            .commit_wip = on_commit_wip,
            .resume_child = on_resume_child,
            .check_red_green = on_check_red_green,
            .classify_risk = on_classify_risk,
            .merge_tips = on_merge_tips,
            .run_fast_checks = on_run_fast_checks,
            .send_approval = on_send_approval,
            .lookup_approval = on_lookup_approval,
            .update_main = on_update_main,
            .run_gate = on_run_gate,
            .write_green_tag = on_write_green_tag,
        };
    }

    fn find_child(self: *IntegrateHost, id: []const u8) ?usize {
        for (0..self.child_count) |i| {
            if (std.mem.eql(u8, self.child_ids[i].get(), id)) return i;
        }
        return null;
    }

    fn set_child_status(
        self: *IntegrateHost,
        id: []const u8,
        status: runtime.ChildStatus,
    ) error{TestUnexpectedResult}!void {
        const idx = self.find_child(id) orelse return error.TestUnexpectedResult;
        var updated = status;
        updated.id = self.child_ids[idx].get();
        self.children[idx] = updated;
    }

    fn on_start_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        var rec: StartedSpec = .{
            .kind = spec.kind,
            .effort = spec.effort,
            .worktree = spec.worktree,
        };
        rec.id.set(spec.id);
        rec.model.set(spec.model);
        rec.base_branch.set(spec.base_branch);
        self.started[self.start_calls] = rec;
        self.start_calls += 1;

        const idx = self.child_count;
        self.child_count += 1;
        self.child_ids[idx] = .{};
        self.child_ids[idx].set(spec.id);
        self.children[idx] = .{ .id = self.child_ids[idx].get(), .state = .running };
        return .{ .ok = try arena.dupe(u8, spec.id) };
    }

    fn on_lookup_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        const idx = self.find_child(id) orelse return null;
        const st = self.children[idx];
        return .{
            .id = try arena.dupe(u8, st.id),
            .state = st.state,
            .result = try arena.dupe(u8, st.result),
            .@"error" = try arena.dupe(u8, st.@"error"),
            .status = st.status,
            .verdict = st.verdict,
            .branch = try arena.dupe(u8, st.branch),
            .head = try arena.dupe(u8, st.head),
            .end_cause = st.end_cause,
            .answer = try arena.dupe(u8, st.answer),
        };
    }

    fn on_resume_child(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.ResumeSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.resume_calls += 1;
        return .{ .refused = "resume is not expected" };
    }

    fn on_inspect_tree(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.TreeState {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        return .{ .branch = self.tree_branch, .dirty = false };
    }

    fn on_run_check(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.check_calls += 1;
        return .passed;
    }

    fn on_commit_wip(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.WipCommitResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.commit_wip_calls += 1;
        return .{ .committed = .{ .branch = "fix/gate-wip", .head = "wip555" } };
    }

    fn on_check_red_green(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RedGreenProof {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.prove_calls += 1;
        return self.proof;
    }

    fn on_classify_risk(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RiskClassification {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.classify_calls += 1;
        return self.risk;
    }

    fn on_merge_tips(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        req: native.MergeRequest,
    ) runtime.CallbackError!native.MergeResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.merge_calls += 1;
        self.merged_tip_count = req.tips.len;
        for (req.tips, 0..) |tip, i| {
            if (i >= self.merged_heads.len) break;
            self.merged_heads[i].set(tip.head);
            self.merged_branches[i].set(tip.branch);
        }
        return .{ .merged = .{
            .candidate = try arena.dupe(u8, CANDIDATE),
            .base = try arena.dupe(u8, self.main.get()),
        } };
    }

    fn on_run_fast_checks(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        target: native.CandidateTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.fast_check_calls += 1;
        std.debug.assert(std.mem.eql(u8, target.candidate, CANDIDATE));
        return .passed;
    }

    fn on_send_approval(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        req: native.ApprovalRequest,
    ) runtime.CallbackError!i64 {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        if (self.approval_calls < self.approval_request_ids.len) {
            self.approval_request_ids[self.approval_calls].set(req.request_id);
        }
        self.approval_calls += 1;
        self.approval_candidate.set(req.candidate);
        return APPROVAL_CALL_ID;
    }

    fn on_lookup_approval(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        call_id: i64,
    ) runtime.CallbackError!?native.ApprovalReply {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        if (self.lookup_fails or call_id != APPROVAL_CALL_ID) return error.Failed;
        const reply = self.approval_reply orelse return null;
        return switch (reply) {
            .approved => |sha| .{ .approved = try arena.dupe(u8, sha) },
            .rejected => |why| .{ .rejected = try arena.dupe(u8, why) },
        };
    }

    /// Compare-and-swap: the ref changes only when `main` equals `expected_old`.
    fn on_update_main(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        update: native.RefUpdate,
    ) runtime.CallbackError!native.RefUpdateResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.update_calls += 1;
        self.update_expected_old.set(update.expected_old);
        if (!std.mem.eql(u8, self.main.get(), update.expected_old)) {
            return .{ .moved = try arena.dupe(u8, self.main.get()) };
        }
        self.main.set(update.new);
        return .{ .updated = try arena.dupe(u8, self.main.get()) };
    }

    fn on_run_gate(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        sha: []const u8,
    ) runtime.CallbackError!native.GateResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.gate_calls += 1;
        self.gate_sha.set(sha);
        return self.gate_result;
    }

    /// Tag store that never overwrites: an existing tag is reported, not written again.
    fn on_write_green_tag(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        sha: []const u8,
    ) runtime.CallbackError!native.TagResult {
        const self: *IntegrateHost = @ptrCast(@alignCast(ctx));
        self.tag_calls += 1;
        const tag = try std.fmt.allocPrint(arena, "green/{s}", .{sha});
        if (std.mem.eql(u8, self.tag.get(), tag)) return .{ .already_exists = tag };
        self.tag.set(tag);
        return .{ .written = tag };
    }
};

const VERIFIED_EVIDENCE = [_]red_green.Evidence{.{
    .@"test" = "workflow.integrate_repro",
    .verdict = .verified,
    .how = .history,
    .detail = "red at base, green at head",
}};

const TWO_TIPS = [_]native.MergeTip{
    .{ .branch = "feat/a", .head = "tipa111" },
    .{ .branch = "feat/b", .head = "tipb222" },
};

const EXEC_ROUTES = [_]strategy.RouteEntry{
    .{ .model = "mock/exec-primary", .effort = .medium },
};

const URGENT_ROUTES = [_]strategy.RouteEntry{
    .{ .model = "claude-subscription/claude-opus-5-5", .effort = .medium },
    .{ .model = "antigravity/gemini-4-neon", .effort = .high },
};

const TEST_ROUTE_TABLE: strategy.RouteTable = .{
    .exec = &EXEC_ROUTES,
    .urgent = &URGENT_ROUTES,
};

fn integrate_opts(
    tdb: *subagents_db.TestDb,
    owner: []const u8,
    host: *IntegrateHost,
    delegated: bool,
) native.Options {
    return .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .integrate,
        .task = "integrate feat/a and feat/b",
        .kind = .integrate,
        .route_table = TEST_ROUTE_TABLE,
        .merge_tips = &TWO_TIPS,
        .publish_delegated = delegated,
        .now_ms = 80_000,
        .callbacks = host.callbacks(),
    };
}

fn lane_merge_opts(
    tdb: *subagents_db.TestDb,
    owner: []const u8,
    host: *IntegrateHost,
    delegated: bool,
) native.Options {
    return .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .lane_merge,
        .task = "fix the lane bug",
        .kind = .fix,
        .route_table = TEST_ROUTE_TABLE,
        .publish_delegated = delegated,
        .now_ms = 81_000,
        .callbacks = host.callbacks(),
    };
}

fn expect_blocked(result: native.StepResult, cause: native.BlockCause) ![]const u8 {
    switch (result) {
        .done => |o| switch (o) {
            .blocked => |b| {
                try testing.expectEqual(cause, b.cause);
                return b.detail;
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        .wait, .failed => return error.TestUnexpectedResult,
    }
}

fn expect_passed(result: native.StepResult) ![]const u8 {
    switch (result) {
        .done => |o| switch (o) {
            .passed => |summary| return summary,
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        .wait, .failed => return error.TestUnexpectedResult,
    }
}

test "native workflow: integrate and lane_merge are native workflows without new baked defaults" {
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .lane_merge),
        native.NativeWorkflow.parse("lane_merge"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .integrate),
        native.NativeWorkflow.parse("integrate"),
    );
    const none = native.GroupPolicy.none;
    try testing.expectEqual(none, native.NativeWorkflow.lane_merge.group_policy());
    try testing.expectEqual(none, native.NativeWorkflow.integrate.group_policy());
    // Every baked strategy name resolves to a native workflow.
    for (std.enums.values(strategy.BakedStrategy)) |baked| {
        try testing.expect(native.NativeWorkflow.parse(@tagName(baked)) != null);
    }
    // The baked default table does not change (section 4.4).
    try testing.expectEqual(strategy.BakedStrategy.lane, strategy.BakedStrategy.default_for(.code));
    try testing.expectEqual(strategy.BakedStrategy.lane, strategy.BakedStrategy.default_for(.fix));
    try testing.expectEqual(
        strategy.BakedStrategy.integrate,
        strategy.BakedStrategy.default_for(.integrate),
    );
    try testing.expectEqual(strategy.RouteRole.urgent, strategy.RouteRole.default_for(.integrate));
}

test "native workflow: integrate merges two tips and fast-forwards on exact approval" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    var host: IntegrateHost = .init();
    const opts = integrate_opts(&tdb, "yw_0000000000008001", &host, true);

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    try testing.expectEqual(run_module.WaitKind.reply, r1.wait.kind);
    try testing.expectEqualStrings("7001", r1.wait.arg);
    try testing.expectEqual(@as(u32, 1), host.merge_calls);
    try testing.expectEqual(@as(usize, 2), host.merged_tip_count);
    try testing.expectEqualStrings("tipa111", host.merged_heads[0].get());
    try testing.expectEqualStrings("tipb222", host.merged_heads[1].get());
    try testing.expectEqualStrings("feat/b", host.merged_branches[1].get());
    try testing.expectEqual(@as(u32, 1), host.fast_check_calls);
    try testing.expectEqual(@as(u32, 1), host.approval_calls);
    try testing.expectEqualStrings(CANDIDATE, host.approval_candidate.get());
    const request_id = host.approval_request_ids[0].get();
    try testing.expect(std.mem.startsWith(u8, request_id, "yw_0000000000008001.wf."));
    try testing.expect(std.mem.endsWith(u8, request_id, ".approve"));
    try testing.expectEqual(@as(u32, 0), host.update_calls);
    try testing.expectEqualStrings(MAIN_START, host.main.get());

    // No reply yet: keep waiting, send nothing again.
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(@as(u32, 1), host.approval_calls);
    try testing.expectEqual(@as(u32, 0), host.update_calls);

    host.approval_reply = .{ .approved = CANDIDATE };
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    const summary = try expect_passed(r3);
    try testing.expect(std.mem.indexOf(u8, summary, "published cand111 to main") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "green/cand111") != null);
    try testing.expectEqual(@as(u32, 1), host.update_calls);
    try testing.expectEqualStrings(MAIN_START, host.update_expected_old.get());
    try testing.expectEqualStrings(CANDIDATE, host.main.get());
    try testing.expectEqual(@as(u32, 1), host.gate_calls);
    try testing.expectEqualStrings(CANDIDATE, host.gate_sha.get());
    try testing.expectEqual(@as(u32, 1), host.tag_calls);
    try testing.expectEqualStrings("green/cand111", host.tag.get());
    try testing.expectEqual(@as(u32, 0), host.start_calls);

    // Replay after the end: zero new host calls, same outcome.
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    _ = try expect_passed(r4);
    try testing.expectEqual(@as(u32, 1), host.merge_calls);
    try testing.expectEqual(@as(u32, 1), host.fast_check_calls);
    try testing.expectEqual(@as(u32, 1), host.approval_calls);
    try testing.expectEqual(@as(u32, 1), host.update_calls);
    try testing.expectEqual(@as(u32, 1), host.gate_calls);
    try testing.expectEqual(@as(u32, 1), host.tag_calls);
}

test "native workflow: integrate refuses fail-closed when main moved or approval is not exact" {
    const gpa = testing.allocator;

    // Main moved before the update: the compare-and-swap is refused and main keeps its value.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        var host: IntegrateHost = .init();
        const opts = integrate_opts(&tdb, "yw_0000000000008002", &host, true);
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.main.set("other999");
        host.approval_reply = .{ .approved = CANDIDATE };
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        const detail = try expect_blocked(r2, .main_moved);
        try testing.expect(std.mem.indexOf(u8, detail, "main000") != null);
        try testing.expect(std.mem.indexOf(u8, detail, "other999") != null);
        try testing.expectEqual(@as(u32, 1), host.update_calls);
        try testing.expectEqualStrings(MAIN_START, host.update_expected_old.get());
        try testing.expectEqualStrings("other999", host.main.get());
        try testing.expectEqual(@as(u32, 0), host.gate_calls);
        try testing.expectEqual(@as(u32, 0), host.tag_calls);
        try testing.expectEqual(@as(u32, 0), host.start_calls);

        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        _ = try expect_blocked(r3, .main_moved);
        try testing.expectEqual(@as(u32, 1), host.update_calls);
    }

    // Main approved another SHA (a prefix of the candidate): no update.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        var host: IntegrateHost = .init();
        const opts = integrate_opts(&tdb, "yw_0000000000008003", &host, true);
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.approval_reply = .{ .approved = "cand11" };
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        _ = try expect_blocked(r2, .approval_mismatch);
        try testing.expectEqual(@as(u32, 0), host.update_calls);
        try testing.expectEqual(@as(u32, 0), host.gate_calls);
        try testing.expectEqualStrings(MAIN_START, host.main.get());
    }

    // Main rejected the candidate: no update.
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        var host: IntegrateHost = .init();
        const opts = integrate_opts(&tdb, "yw_0000000000008004", &host, true);
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.approval_reply = .{ .rejected = "hold for the release" };
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        _ = try expect_blocked(r2, .approval_rejected);
        try testing.expectEqual(@as(u32, 0), host.update_calls);
        try testing.expectEqualStrings(MAIN_START, host.main.get());
    }
}

test "native workflow: integrate without delegation stops at ready after fast checks" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    var host: IntegrateHost = .init();
    const opts = integrate_opts(&tdb, "yw_0000000000008005", &host, false);

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const summary = try expect_passed(r1);
    try testing.expect(std.mem.startsWith(u8, summary, "ready at cand111"));
    try testing.expectEqual(@as(u32, 1), host.merge_calls);
    try testing.expectEqual(@as(u32, 1), host.fast_check_calls);
    try testing.expectEqual(@as(u32, 0), host.approval_calls);
    try testing.expectEqual(@as(u32, 0), host.update_calls);
    try testing.expectEqual(@as(u32, 0), host.gate_calls);
    try testing.expectEqual(@as(u32, 0), host.tag_calls);
    try testing.expectEqualStrings(MAIN_START, host.main.get());
}

test "native workflow: integrate red gate writes no tag and starts one fix lane on route urgent" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    var host: IntegrateHost = .init();
    host.gate_result = .{ .red = .{ .exit_code = 1, .detail = "test_server failed" } };
    const opts = integrate_opts(&tdb, "yw_0000000000008006", &host, true);

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    host.approval_reply = .{ .approved = CANDIDATE };

    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(run_module.WaitKind.subagent, r2.wait.kind);
    try testing.expectEqualStrings(CANDIDATE, host.main.get());
    try testing.expectEqual(@as(u32, 1), host.gate_calls);
    try testing.expectEqual(@as(u32, 0), host.tag_calls);
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    const first = host.started[0];
    try testing.expectEqual(run_module.TaskKind.fix, first.kind);
    try testing.expectEqualStrings("claude-subscription/claude-opus-5-5", first.model.get());
    try testing.expectEqual(@as(?strategy.Effort, .medium), first.effort);
    try testing.expect(first.worktree);
    try testing.expectEqualStrings(CANDIDATE, first.base_branch.get());
    try testing.expectEqualStrings(first.id.get(), r2.wait.arg);

    // Quota on route 1: commit WIP, then a new run on Neon high (never a resume).
    try host.set_child_status(first.id.get(), .{
        .id = "",
        .state = .failed,
        .end_cause = .quota,
        .branch = "fix/gate",
        .head = "wip444",
        .answer = "half done",
    });
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    try testing.expect(r3 == .wait);
    try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 0), host.resume_calls);
    const second = host.started[1];
    try testing.expect(!std.mem.eql(u8, first.id.get(), second.id.get()));
    try testing.expectEqual(run_module.TaskKind.fix, second.kind);
    try testing.expectEqualStrings("antigravity/gemini-4-neon", second.model.get());
    try testing.expectEqual(@as(?strategy.Effort, .high), second.effort);
    try testing.expectEqualStrings("fix/gate-wip", second.base_branch.get());

    try host.set_child_status(second.id.get(), .{
        .id = "",
        .state = .done,
        .status = .pass,
        .result = "gate fixed",
        .branch = "fix/gate",
        .head = "fix999",
    });
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    const detail = try expect_blocked(r4, .gate_red);
    try testing.expect(std.mem.indexOf(u8, detail, "no green tag") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "gate fixed") != null);
    try testing.expectEqual(@as(u32, 0), host.tag_calls);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.gate_calls);

    var r5 = try native.step(gpa, opts);
    defer r5.deinit(gpa);
    _ = try expect_blocked(r5, .gate_red);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 0), host.tag_calls);
}

test "native workflow: lane_merge without delegation stops at ready and never touches main" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    var host: IntegrateHost = .init();
    const opts = lane_merge_opts(&tdb, "yw_0000000000008007", &host, false);

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    try testing.expectEqualStrings("mock/exec-primary", host.started[0].model.get());
    try host.set_child_status(r1.wait.arg, .{
        .id = "",
        .state = .done,
        .status = .pass,
        .result = "bug fixed",
        .branch = "feat/lane-s8",
        .head = "lane777",
    });

    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);
    try host.set_child_status(r2.wait.arg, .{
        .id = "",
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "looks good",
    });

    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    const summary = try expect_passed(r3);
    try testing.expect(std.mem.startsWith(u8, summary, "ready at lane777"));
    try testing.expectEqual(native.LaneOutcome.ready, native.lane_outcome(r3.done));
    try testing.expectEqual(@as(u32, 0), host.merge_calls);
    try testing.expectEqual(@as(u32, 0), host.fast_check_calls);
    try testing.expectEqual(@as(u32, 0), host.approval_calls);
    try testing.expectEqual(@as(u32, 0), host.update_calls);
    try testing.expectEqual(@as(u32, 0), host.gate_calls);
    try testing.expectEqual(@as(u32, 0), host.tag_calls);
    try testing.expectEqualStrings(MAIN_START, host.main.get());
}

test "native workflow: lane_merge delegated publish recovers at every integration commit" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000008008";
    var host: IntegrateHost = .init();
    const opts = lane_merge_opts(&tdb, owner, &host, true);

    // 1. Lane work: crash between start_child and journal_child does not start a second run.
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    const subagent_id = try gpa.dupe(u8, r1.wait.arg);
    defer gpa.free(subagent_id);
    try tdb.db.exec("UPDATE workflow_step SET child = '' WHERE n = 1");
    var r1_rec = try native.step(gpa, opts);
    defer r1_rec.deinit(gpa);
    try testing.expect(r1_rec == .wait);
    try testing.expectEqual(@as(u32, 1), host.start_calls);

    // 2. Lane ready at lane777 -> merge -> fast checks -> approval request.
    try host.set_child_status(subagent_id, .{
        .id = "",
        .state = .done,
        .status = .pass,
        .result = "bug fixed",
        .branch = "feat/lane-s8",
        .head = "lane777",
    });
    var r2_rev = try native.step(gpa, opts);
    defer r2_rev.deinit(gpa);
    try testing.expect(r2_rev == .wait);
    try testing.expectEqual(run_module.TaskKind.review, host.started[1].kind);
    try host.set_child_status(r2_rev.wait.arg, .{
        .id = "",
        .state = .done,
        .status = .pass,
        .verdict = .approve,
        .result = "looks good",
    });

    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(run_module.WaitKind.reply, r2.wait.kind);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqual(@as(u32, 1), host.prove_calls);
    try testing.expectEqual(@as(u32, 1), host.classify_calls);
    try testing.expectEqual(@as(u32, 1), host.merge_calls);
    try testing.expectEqual(@as(usize, 1), host.merged_tip_count);
    try testing.expectEqualStrings("lane777", host.merged_heads[0].get());
    try testing.expectEqualStrings("feat/lane-s8", host.merged_branches[0].get());
    try testing.expectEqual(@as(u32, 1), host.fast_check_calls);
    try testing.expectEqual(@as(u32, 1), host.approval_calls);

    // 3. Crash between send_approval and journal_child: the request is sent again with the
    // same deterministic request id; no earlier step runs again.
    try tdb.db.exec("UPDATE workflow_step SET child = '' WHERE verb = 'decide'");
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    try testing.expect(r3 == .wait);
    try testing.expectEqual(@as(u32, 2), host.approval_calls);
    try testing.expectEqualStrings(
        host.approval_request_ids[0].get(),
        host.approval_request_ids[1].get(),
    );
    try testing.expectEqual(@as(u32, 1), host.merge_calls);
    try testing.expectEqual(@as(u32, 1), host.fast_check_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);

    // 4. Exact approval -> fast-forward -> gate green -> tag.
    host.approval_reply = .{ .approved = CANDIDATE };
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    _ = try expect_passed(r4);
    try testing.expectEqual(@as(u32, 1), host.update_calls);
    try testing.expectEqualStrings(CANDIDATE, host.main.get());
    try testing.expectEqual(@as(u32, 1), host.gate_calls);
    try testing.expectEqual(@as(u32, 1), host.tag_calls);

    // 5. Crash after the compare-and-swap and before its journal commit: the retry finds main
    // at the approved candidate and does not refuse a publish that already happened.
    try tdb.db.exec(
        "UPDATE workflow_step SET state = 'pending', result = NULL, ended = 0 " ++
            "WHERE n = (SELECT MAX(n) FROM workflow_step WHERE verb = 'integrate')",
    );
    try tdb.db.exec("DELETE FROM workflow_step WHERE verb = 'gate'");
    // The crash came before the gate, so the tag store has no tag yet.
    host.tag = .{};
    var r5 = try native.step(gpa, opts);
    defer r5.deinit(gpa);
    const summary = try expect_passed(r5);
    try testing.expect(std.mem.indexOf(u8, summary, "published cand111 to main") != null);
    try testing.expectEqual(@as(u32, 2), host.update_calls);
    try testing.expectEqualStrings(CANDIDATE, host.main.get());
    try testing.expectEqual(@as(u32, 2), host.gate_calls);
    try testing.expectEqual(@as(u32, 2), host.tag_calls);

    // 6. Final replay: zero new host calls; every journal row is done.
    var r6 = try native.step(gpa, opts);
    defer r6.deinit(gpa);
    _ = try expect_passed(r6);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.merge_calls);
    try testing.expectEqual(@as(u32, 2), host.approval_calls);
    try testing.expectEqual(@as(u32, 2), host.update_calls);
    try testing.expectEqual(@as(u32, 2), host.gate_calls);
    try testing.expectEqual(@as(u32, 2), host.tag_calls);
    try testing.expectEqual(@as(u32, 0), host.resume_calls);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const rows = try journal.journal_load(tdb.db, arena_state.allocator(), owner);
    for (rows) |row| {
        try testing.expectEqual(journal.State.done, row.state);
    }
}

const SUBAGENT_ROUTES = [_]strategy.RouteEntry{
    .{ .model = "mock/subagent-primary", .effort = .high },
};

/// Runs a delegated integrate until the first step that does not wait for the approval reply.
fn run_to_approval(gpa: std.mem.Allocator, opts: native.Options) !void {
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    try testing.expectEqual(run_module.WaitKind.reply, r1.wait.kind);
}

test "native workflow: integrate blocks on empty tips, an empty tip head, or missing callbacks" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Empty merge_tips: blocked before any host call.
    {
        var host: IntegrateHost = .init();
        var opts = integrate_opts(&tdb, "yw_0000000000008011", &host, true);
        opts.merge_tips = &.{};
        var res = try native.step(gpa, opts);
        defer res.deinit(gpa);
        _ = try expect_blocked(res, .invalid_config);
        try testing.expectEqual(@as(u32, 0), host.merge_calls);
    }

    // One tip without a head SHA: blocked before any host call.
    {
        const tips = [_]native.MergeTip{
            .{ .branch = "feat/a", .head = "tipa111" },
            .{ .branch = "feat/b", .head = "" },
        };
        var host: IntegrateHost = .init();
        var opts = integrate_opts(&tdb, "yw_0000000000008012", &host, true);
        opts.merge_tips = &tips;
        var res = try native.step(gpa, opts);
        defer res.deinit(gpa);
        _ = try expect_blocked(res, .invalid_config);
        try testing.expectEqual(@as(u32, 0), host.merge_calls);
    }

    // A missing post-publish callback: blocked before the approval; main not updated.
    const Missing = enum { update_main, run_gate, write_green_tag };
    const owners = [_][]const u8{
        "yw_0000000000008013",
        "yw_0000000000008014",
        "yw_0000000000008015",
    };
    for (std.enums.values(Missing), owners) |missing, owner| {
        var host: IntegrateHost = .init();
        var opts = integrate_opts(&tdb, owner, &host, true);
        const cause: native.BlockCause = switch (missing) {
            .update_main => blk: {
                opts.callbacks.update_main = null;
                break :blk .invalid_config;
            },
            .run_gate => blk: {
                opts.callbacks.run_gate = null;
                break :blk .no_checks;
            },
            .write_green_tag => blk: {
                opts.callbacks.write_green_tag = null;
                break :blk .invalid_config;
            },
        };
        var res = try native.step(gpa, opts);
        defer res.deinit(gpa);
        _ = try expect_blocked(res, cause);
        try testing.expectEqual(@as(u32, 0), host.approval_calls);
        try testing.expectEqual(@as(u32, 0), host.update_calls);
        try testing.expectEqualStrings(MAIN_START, host.main.get());
    }
}

test "native workflow: integrate refuses an empty approved SHA after a transient lookup error" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    var host: IntegrateHost = .init();
    const opts = integrate_opts(&tdb, "yw_0000000000008016", &host, true);
    try run_to_approval(gpa, opts);

    // A lookup error does not seal the approval step: the next pass looks up again.
    host.lookup_fails = true;
    host.approval_reply = .{ .approved = CANDIDATE };
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .failed);

    host.lookup_fails = false;
    host.approval_reply = .{ .approved = "" };
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    _ = try expect_blocked(r3, .approval_mismatch);
    try testing.expectEqual(@as(u32, 1), host.approval_calls);
    try testing.expectEqual(@as(u32, 0), host.update_calls);
    try testing.expectEqualStrings(MAIN_START, host.main.get());
}

test "native workflow: integrate recovers between write_green_tag and its journal commit" {
    const gpa = testing.allocator;
    {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        var host: IntegrateHost = .init();
        const opts = integrate_opts(&tdb, "yw_0000000000008017", &host, true);
        try run_to_approval(gpa, opts);
        host.approval_reply = .{ .approved = CANDIDATE };
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        _ = try expect_passed(r2);
        try testing.expectEqual(@as(u32, 1), host.tag_calls);

        // Crash after the tag write and before journal_end: the tag step is open again.
        try tdb.db.exec(
            "UPDATE workflow_step SET state = 'pending', result = NULL, ended = 0 " ++
                "WHERE n = (SELECT MAX(n) FROM workflow_step WHERE verb = 'gate')",
        );
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        const summary = try expect_passed(r3);
        try testing.expect(std.mem.indexOf(u8, summary, "tag green/cand111") != null);
        try testing.expectEqual(@as(u32, 2), host.tag_calls);
        try testing.expectEqualStrings("green/cand111", host.tag.get());
        try testing.expectEqual(@as(u32, 1), host.update_calls);
        try testing.expectEqual(@as(u32, 1), host.gate_calls);

        var r4 = try native.step(gpa, opts);
        defer r4.deinit(gpa);
        _ = try expect_passed(r4);
        try testing.expectEqual(@as(u32, 2), host.tag_calls);
    }
    {
        // A tag that exists before the first write is refused.
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        var host: IntegrateHost = .init();
        host.tag.set("green/cand111");
        const opts = integrate_opts(&tdb, "yw_0000000000008018", &host, true);
        try run_to_approval(gpa, opts);
        host.approval_reply = .{ .approved = CANDIDATE };
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        _ = try expect_blocked(r2, .publish_failed);
        try testing.expectEqual(@as(u32, 1), host.tag_calls);
    }
}

test "native workflow: integrate replays failed or corrupt journal records fail closed" {
    const gpa = testing.allocator;
    const cases = [_][:0]const u8{
        // A failed approval step never decodes as approved, even with an ok record.
        "UPDATE workflow_step SET state = 'failed', " ++
            "result = '{\"status\":\"ok\",\"candidate\":\"cand111\",\"detail\":\"cand111\"}' " ++
            "WHERE verb = 'decide'",
        // A done approval for another SHA is refused.
        "UPDATE workflow_step SET state = 'done', " ++
            "result = '{\"status\":\"ok\",\"candidate\":\"other99\",\"detail\":\"other99\"}' " ++
            "WHERE verb = 'decide'",
        // A merge record with an empty candidate fails without a panic.
        "UPDATE workflow_step SET " ++
            "result = '{\"status\":\"ok\",\"candidate\":\"\",\"base\":\"main000\"}' WHERE n = 1",
    };
    for (cases) |sql| {
        var tdb = try subagents_db.TestDb.init();
        defer tdb.deinit();
        var host: IntegrateHost = .init();
        const opts = integrate_opts(&tdb, "yw_0000000000008019", &host, true);
        try run_to_approval(gpa, opts);
        try tdb.db.exec(sql);
        host.approval_reply = .{ .approved = CANDIDATE };
        var res = try native.step(gpa, opts);
        defer res.deinit(gpa);
        try testing.expect(res == .failed);
        try testing.expectEqual(@as(u32, 1), host.approval_calls);
        try testing.expectEqual(@as(u32, 0), host.update_calls);
        try testing.expectEqualStrings(MAIN_START, host.main.get());
    }
}

test "native workflow: integrate fix lane falls back to subagent routes without urgent routes" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    var host: IntegrateHost = .init();
    host.gate_result = .{ .red = .{ .exit_code = 1, .detail = "test_server failed" } };
    var opts = integrate_opts(&tdb, "yw_0000000000008020", &host, true);
    opts.route_table = .{ .exec = &EXEC_ROUTES };
    opts.subagent_routes = &SUBAGENT_ROUTES;
    try run_to_approval(gpa, opts);
    host.approval_reply = .{ .approved = CANDIDATE };
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    try testing.expect(r2 == .wait);
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(run_module.TaskKind.fix, host.started[0].kind);
    try testing.expectEqualStrings("mock/subagent-primary", host.started[0].model.get());
    try testing.expectEqual(@as(u32, 0), host.tag_calls);
}
