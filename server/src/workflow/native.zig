//! Native Zig durable workflows (`plain`, `solo`, `lane`, `lane_merge`, `review`,
//! `review_panel`, `finding`, `finding_fan`, `design`, `docs`, and `integrate`) backed by
//! `workflow_step`.
//!
//! Each step replays from the top against `journal.zig`. Done steps return their journaled
//! records with zero callback re-invocation. Running child steps suspend with `runtime.Wait`
//! and resume when `lookup_child` reports a terminal child state.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const branch_ledger = @import("../subagent/branch_ledger.zig");
const red_green = @import("../subagent/red_green.zig");

const run_module = @import("../subagent/run.zig");
const strategy = @import("../subagent/strategy.zig");
const journal = @import("journal.zig");
const native_integrate = @import("native_integrate.zig");
const native_lane = @import("native_lane.zig");
const native_strategies = @import("native_strategies.zig");
const runtime = @import("runtime.zig");

/// Maximum quota reset timer waits after a configured route list is spent before blocking.
pub const MAX_QUOTA_WAITS: u32 = 3;

/// Fallback timer backoff (1 minute) when a quota failure omits `reset_at_ms`.
pub const DEFAULT_QUOTA_BACKOFF_MS: i64 = 60_000;

/// Default maximum same-run rework cycles allowed in `lane`.
pub const DEFAULT_REWORK_MAX: u32 = 1;

/// Default subagent turn budget for `lane` before sending a wrap-up steer.
pub const DEFAULT_TURN_BUDGET: u32 = 25;

/// Percentage of `turn_budget` at which `lane` sends one wrap-up steer mail.
pub const TURN_BUDGET_WARN_PERCENT: u32 = 80;

/// Maximum concurrent read-only reviewers in a `review_panel` fan-out.
pub const MAX_REVIEW_PANEL_MEMBERS: usize = 3;

/// Maximum concurrent read-only sub-question subagents in a `finding_fan` fan-out.
pub const MAX_FINDING_FAN_MEMBERS: usize = 4;

/// Closed supervision policy governing member failure handling in fan-out strategies.
pub const GroupPolicy = run_module.GroupPolicy;

/// Closed set of review panel scopes (at most 3 reviewers at the same tip).
pub const ReviewScope = enum {
    policy,
    tests,
    behavior,

    pub fn parse(name: []const u8) ?ReviewScope {
        return std.meta.stringToEnum(ReviewScope, name);
    }
};

/// Default scopes used by `review_panel` when `Options.review_scopes` is empty.
pub const DEFAULT_REVIEW_PANEL_SCOPES: [MAX_REVIEW_PANEL_MEMBERS]ReviewScope = .{
    .policy,
    .tests,
    .behavior,
};

/// Built-in native workflows implemented directly in Zig.
pub const NativeWorkflow = run_module.NativeWorkflow;

/// Closed set of typed causes why a native workflow ended in `blocked`.
pub const BlockCause = enum {
    subagent_failed,
    subagent_issues,
    dirty_tree,
    main_branch,
    check_failed,
    no_checks,
    refused,
    quota_exhausted,
    wip_commit_failed,
    missing_red_green,
    review_changes_requested,
    review_failed,
    rework_exhausted,
    panel_member_failed,
    fan_member_failed,
    synthesis_failed,
    invalid_config,
    merge_conflict,
    approval_rejected,
    approval_mismatch,
    main_moved,
    publish_failed,
    gate_red,
    failed_after_side_effect,
    source_revision_changed,
};

/// Closed set of stages traversed by the `lane` workflow.
pub const LaneStage = enum {
    work,
    accept,
    rework,
    check,
    prove,
    classify,
    review,
    judge,
    ready,
    blocked,
};

/// Closed terminal classification for `lane`: `ready` (waiting for merge) or `blocked`.
pub const LaneOutcome = enum {
    ready,
    blocked,
};

/// Maps a native workflow `Outcome` into its closed `LaneOutcome` tag.
pub fn lane_outcome(outcome: Outcome) LaneOutcome {
    return switch (outcome) {
        .passed => .ready,
        .reviewed => |rev| switch (rev.verdict) {
            .approve => .ready,
            .changes => .blocked,
        },
        .blocked => .blocked,
    };
}

/// Closed drift escalation level observed on a live coding subagent.
pub const DriftLevel = enum(u8) {
    none = 0,
    level_1 = 1,
    level_2 = 2,

    /// Converts raw `Run.drift` and `Run.drift_level` telemetry into a closed `DriftLevel`.
    pub fn from_status(drift: run_module.Drift, raw_level: u8) DriftLevel {
        if (drift == .none or raw_level == 0) return .none;
        if (raw_level == 1) return .level_1;
        return .level_2;
    }
};

/// Returns true when `turn_count` has reached the warning threshold for `turn_budget`.
pub fn should_warn_turn_budget(turn_count: u32, turn_budget: u32) bool {
    if (turn_budget == 0) return false;
    return @as(u64, turn_count) * 100 >= @as(u64, turn_budget) * TURN_BUDGET_WARN_PERCENT;
}

/// Recipient category for a journaled steer or focus notice.
pub const SteerRecipient = enum {
    subagent,
    parent,
};

/// Closed kind of steer or focus notice emitted during `lane` work.
pub const SteerKind = enum {
    drift_level_1,
    drift_level_2,
    turn_budget,
};

/// Typed steer or parent focus notice passed to `NativeCallbacks.send_steer`.
pub const SteerMessage = struct {
    recipient: SteerRecipient,
    kind: SteerKind,
    target_run: []const u8,
    subagent_run: []const u8 = "",
    text: []const u8,
};

/// Typed same-run rework request passed to `NativeCallbacks.resume_child`.
/// Rework always resumes the existing subagent run; it never performs a cross-provider resume.
pub const ResumeSpec = struct {
    id: []const u8,
    message: []const u8,
    step_key: []const u8,
};

/// Structured red/green proof supplied by `NativeCallbacks.check_red_green`.
pub const RedGreenProof = struct {
    evidence: []const red_green.Evidence = &.{},
    not_checked_reason: []const u8 = "",
};

/// Closed outcome of evaluating red/green proof for a task kind.
pub const RedGreenEval = union(enum) {
    verified: void,
    missing: []const u8,
};

/// Evaluates typed `red_green.Evidence` for `kind`:
/// - `.fix` requires at least one evidence entry and every entry `.verified` (never `not_checked`).
/// - `.code` requires every named test entry `.verified`, or an explicit `not_checked_reason` when
///   no named tests were supplied.
/// - Other kinds require every supplied evidence entry `.verified`.
pub fn evaluate_red_green(
    arena: Allocator,
    kind: run_module.TaskKind,
    proof: RedGreenProof,
) Allocator.Error!RedGreenEval {
    for (proof.evidence) |item| {
        switch (item.verdict) {
            .verified => {},
            .not_red_at_base, .not_green_at_head, .could_not_run => {
                const detail = if (item.detail.len > 0)
                    try std.fmt.allocPrint(
                        arena,
                        "test {s} red/green verdict is {s}: {s}",
                        .{ item.@"test", @tagName(item.verdict), item.detail },
                    )
                else
                    try std.fmt.allocPrint(
                        arena,
                        "test {s} red/green verdict is {s}",
                        .{ item.@"test", @tagName(item.verdict) },
                    );
                return .{ .missing = detail };
            },
        }
    }

    switch (kind) {
        .fix => {
            if (proof.evidence.len == 0) {
                return .{ .missing = "fix task requires a verified red/green test pair" };
            }
            return .verified;
        },
        .code => {
            if (proof.evidence.len > 0) return .verified;
            const trimmed = std.mem.trim(u8, proof.not_checked_reason, " \t\r\n");
            if (trimmed.len > 0) return .verified;
            return .{
                .missing = "code task requires verified red/green proof or a not_checked reason",
            };
        },
        .review, .investigate, .design, .docs, .integrate, .eval, .summarize => return .verified,
    }
}

/// Typed diff risk classification input supplied by `NativeCallbacks.classify_risk`.
pub const RiskClassification = struct {
    reasons: []const []const u8 = &.{},

    /// Evaluates typed risk reasons; empty slice means the diff is non-risky.
    pub fn evaluate(self: RiskClassification) []const []const u8 {
        return self.reasons;
    }
};

const MainBranch = enum {
    main,
    master,
};

/// Returns true when `branch` names a protected default integration branch.
pub fn is_main_branch(branch: []const u8) bool {
    return std.meta.stringToEnum(MainBranch, branch) != null;
}

/// Typed git worktree snapshot supplied by the host boundary.
pub const TreeState = struct {
    branch: []const u8,
    dirty: bool,

    pub fn on_main_branch(state: TreeState) bool {
        return is_main_branch(state.branch);
    }
};

/// Typed target identifying the completed child worktree for tree inspection and checks.
pub const CheckTarget = struct {
    child_id: []const u8,
    branch: []const u8 = "",
    head: []const u8 = "",
};

/// Typed outcome of running the project check command.
pub const CheckResult = union(enum) {
    passed: void,
    failed: struct {
        exit_code: i32,
        output: []const u8 = "",
    },
    missing_config: void,
};

/// Typed request for a deterministic verifier command pinned on a `finding` workflow.
pub const VerifierRequest = struct {
    command: []const u8,
    child_id: []const u8 = "",
    branch: []const u8 = "",
    head: []const u8 = "",
};

/// Typed result of running a deterministic verifier command.
pub const VerifierResult = struct {
    exit_code: i32,
    tail: []const u8 = "",
};

/// Typed review outcome produced by `review` and `review_panel`.
pub const ReviewOutcome = struct {
    verdict: branch_ledger.Verdict,
    blockers: []const []const u8 = &.{},
    summary: []const u8 = "",
};

/// Typed outcome of committing work in progress on a lane branch before route fallback.
pub const WipCommitResult = union(enum) {
    committed: struct {
        branch: []const u8,
        head: []const u8,
    },
    clean: struct {
        branch: []const u8,
        head: []const u8,
    },
    failed: []const u8,
};

/// One frozen tip merged by `integrate` or `lane_merge` in the warm integration clone.
pub const MergeTip = struct {
    branch: []const u8 = "",
    head: []const u8,
};

/// Typed request to merge frozen tips on top of the current `main` in the warm clone.
pub const MergeRequest = struct {
    tips: []const MergeTip,
};

/// Typed merge outcome: `base` is the `main` SHA recorded at merge time (the compare-and-swap
/// old value); `candidate` is the merge SHA that main must approve exactly.
pub const MergeResult = union(enum) {
    merged: struct {
        candidate: []const u8,
        base: []const u8,
    },
    conflict: []const u8,
};

/// Typed target for checks on an integration candidate.
pub const CandidateTarget = struct {
    candidate: []const u8,
    base: []const u8,
};

/// Typed approval request sent to main for the exact candidate SHA.
/// `request_id` is `<owner>.wf.<step>.approve`: deterministic per workflow run and journal step,
/// so a host can drop a resent request without a collision across runs.
pub const ApprovalRequest = struct {
    request_id: []const u8,
    candidate: []const u8,
    base: []const u8,
    tips: []const MergeTip,
};

/// Typed reply of main to an `ApprovalRequest`.
pub const ApprovalReply = union(enum) {
    approved: []const u8,
    rejected: []const u8,
};

/// Typed compare-and-swap fast-forward of `main` from `expected_old` to `new`.
pub const RefUpdate = struct {
    expected_old: []const u8,
    new: []const u8,
};

/// Typed outcome of a `RefUpdate`. `moved` means `main` did not equal `expected_old` and the
/// host did not change the ref.
pub const RefUpdateResult = union(enum) {
    updated: []const u8,
    moved: []const u8,
    failed: []const u8,
};

/// Typed outcome of the full project gate on a published SHA.
pub const GateResult = union(enum) {
    green: void,
    red: struct {
        exit_code: i32,
        detail: []const u8 = "",
    },
    missing_config: void,
};

/// Typed outcome of writing the `green/<sha>` tag. A host that never overwrites a tag returns
/// `already_exists` with the tag name when the tag is already there; the workflow accepts it only
/// on a retry after a host restart (attempt > 1) for the expected `green/<sha>`.
pub const TagResult = union(enum) {
    written: []const u8,
    already_exists: []const u8,
    failed: []const u8,
};

/// Returns true when a terminal child status requires WIP commit and route fallback.
/// Triggers only for `quota`, `login`, or `provider` with `content_flagged`.
/// Never triggers for `connection`, `overload`, `start`, `cancelled`, `none`, etc.
pub fn triggers_route_fallback(status: runtime.ChildStatus) bool {
    return fallback_for_cause(status.end_cause, status.content_flagged);
}

pub fn fallback_for_cause(end_cause: run_module.EndCause, content_flagged: bool) bool {
    return switch (end_cause) {
        .quota, .login => true,
        .provider => content_flagged,
        .none,
        .done,
        .connection,
        .overload,
        .context_limit,
        .start,
        .tool,
        .crash,
        .cancelled,
        .host_restart,
        .other,
        .limit,
        .step_limit,
        .no_report,
        => false,
    };
}

pub const DecodeError = error{
    OutOfMemory,
    InvalidOutcome,
};

pub const OutcomeTag = enum {
    passed,
    reviewed,
    blocked,
};

/// Terminal typed outcome produced by a native workflow.
pub const Outcome = union(enum) {
    passed: []const u8,
    reviewed: ReviewOutcome,
    blocked: struct {
        cause: BlockCause,
        detail: []const u8,
    },

    pub fn deinit(self: *Outcome, gpa: Allocator) void {
        switch (self.*) {
            .passed => |s| gpa.free(s),
            .reviewed => |rev| {
                for (rev.blockers) |blocker| gpa.free(blocker);
                if (rev.blockers.len > 0) gpa.free(rev.blockers);
                if (rev.summary.len > 0) gpa.free(rev.summary);
            },
            .blocked => |b| gpa.free(b.detail),
        }
        self.* = undefined;
    }

    /// Encodes the outcome as canonical JSON for `runtime.Result.done`.
    pub fn encode_json(self: Outcome, gpa: Allocator) Allocator.Error![]u8 {
        return switch (self) {
            .passed => |summary| std.json.Stringify.valueAlloc(gpa, .{
                .status = @tagName(OutcomeTag.passed),
                .summary = summary,
            }, .{}),
            .reviewed => |rev| std.json.Stringify.valueAlloc(gpa, .{
                .status = @tagName(OutcomeTag.reviewed),
                .verdict = @tagName(rev.verdict),
                .blockers = rev.blockers,
                .summary = rev.summary,
            }, .{}),
            .blocked => |b| std.json.Stringify.valueAlloc(gpa, .{
                .status = @tagName(OutcomeTag.blocked),
                .cause = @tagName(b.cause),
                .detail = b.detail,
            }, .{}),
        };
    }

    /// Decodes a canonical JSON outcome produced by `encode_json`.
    pub fn decode_json(gpa: Allocator, text: []const u8) DecodeError!Outcome {
        const Wire = struct {
            status: []const u8 = "",
            summary: []const u8 = "",
            verdict: []const u8 = "",
            blockers: []const []const u8 = &.{},
            cause: []const u8 = "",
            detail: []const u8 = "",
        };
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const wire = std.json.parseFromSliceLeaky(
            Wire,
            arena_state.allocator(),
            text,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidOutcome,
        };
        const tag = std.meta.stringToEnum(OutcomeTag, wire.status) orelse
            return error.InvalidOutcome;
        return switch (tag) {
            .passed => .{ .passed = try gpa.dupe(u8, wire.summary) },
            .reviewed => blk: {
                const verdict = branch_ledger.Verdict.parse(wire.verdict) catch
                    return error.InvalidOutcome;
                const blockers = try dupe_strings(gpa, wire.blockers);
                errdefer free_strings(gpa, blockers);
                const summary = if (wire.summary.len > 0)
                    try gpa.dupe(u8, wire.summary)
                else
                    "";
                break :blk .{ .reviewed = .{
                    .verdict = verdict,
                    .blockers = blockers,
                    .summary = summary,
                } };
            },
            .blocked => .{ .blocked = .{
                .cause = std.meta.stringToEnum(BlockCause, wire.cause) orelse
                    return error.InvalidOutcome,
                .detail = try gpa.dupe(u8, wire.detail),
            } },
        };
    }
};

/// Duplicates a slice of strings into `gpa`-owned storage.
pub fn dupe_strings(gpa: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    if (items.len == 0) return &.{};
    const out = try gpa.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (items, 0..) |item, i| {
        out[i] = try gpa.dupe(u8, item);
        filled += 1;
    }
    return out;
}

/// Frees a slice of strings returned by `dupe_strings`.
pub fn free_strings(gpa: Allocator, items: []const []const u8) void {
    for (items) |item| gpa.free(item);
    if (items.len > 0) gpa.free(items);
}

/// Typed result of one replay pass of a native workflow.
pub const StepResult = union(enum) {
    done: Outcome,
    wait: runtime.Wait,
    failed: []u8,

    pub fn deinit(self: *StepResult, gpa: Allocator) void {
        switch (self.*) {
            .done => |*o| o.deinit(gpa),
            .wait => |w| gpa.free(w.arg),
            .failed => |s| gpa.free(s),
        }
        self.* = undefined;
    }

    /// Transfers this step result into a scheduler-compatible `runtime.Result`.
    pub fn into_runtime_result(self: *StepResult, gpa: Allocator) Allocator.Error!runtime.Result {
        switch (self.*) {
            .done => |*o| {
                const encoded = try o.encode_json(gpa);
                o.deinit(gpa);
                self.* = undefined;
                return .{ .done = encoded };
            },
            .wait => |w| {
                self.* = undefined;
                return .{ .wait = w };
            },
            .failed => |msg| {
                self.* = undefined;
                return .{ .failed = msg };
            },
        }
    }
};

/// Typed host callbacks for native workflows, composing `runtime.Callbacks`.
pub const NativeCallbacks = struct {
    ctx: *anyopaque,
    start_child: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult,
    lookup_child: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus,
    tree_ctx: ?*anyopaque = null,
    inspect_tree: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError!TreeState = null,
    run_check: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError!CheckResult = null,
    commit_wip: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError!WipCommitResult = null,
    resume_child: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        spec: ResumeSpec,
    ) runtime.CallbackError!runtime.StartResult = null,
    send_steer: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        steer: SteerMessage,
    ) runtime.CallbackError!void = null,
    check_red_green: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError!RedGreenProof = null,
    classify_risk: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError!RiskClassification = null,
    cancel_child: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        id: []const u8,
        reason: []const u8,
    ) runtime.CallbackError!void = null,
    run_verifier: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        req: VerifierRequest,
    ) runtime.CallbackError!VerifierResult = null,
    collect_open_decisions: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError![]const []const u8 = null,
    merge_tips: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        req: MergeRequest,
    ) runtime.CallbackError!MergeResult = null,
    run_fast_checks: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CandidateTarget,
    ) runtime.CallbackError!CheckResult = null,
    send_approval: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        req: ApprovalRequest,
    ) runtime.CallbackError!i64 = null,
    lookup_approval: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        call_id: i64,
    ) runtime.CallbackError!?ApprovalReply = null,
    update_main: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        update: RefUpdate,
    ) runtime.CallbackError!RefUpdateResult = null,
    run_gate: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        sha: []const u8,
    ) runtime.CallbackError!GateResult = null,
    write_green_tag: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        sha: []const u8,
    ) runtime.CallbackError!TagResult = null,
    current_revision: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
    ) runtime.CallbackError![]const u8 = null,

    pub fn from_runtime(
        base: runtime.Callbacks,
        tree_ctx: ?*anyopaque,
        inspect_tree: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            target: CheckTarget,
        ) runtime.CallbackError!TreeState,
        run_check: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            target: CheckTarget,
        ) runtime.CallbackError!CheckResult,
    ) NativeCallbacks {
        return .{
            .ctx = base.ctx,
            .start_child = base.start_child,
            .lookup_child = base.lookup_child,
            .tree_ctx = tree_ctx,
            .inspect_tree = inspect_tree,
            .run_check = run_check,
            .current_revision = base.current_revision,
        };
    }

    pub fn effective_tree_ctx(self: NativeCallbacks) *anyopaque {
        return self.tree_ctx orelse self.ctx;
    }
};

/// Inputs for one native workflow replay pass.
pub const Options = struct {
    db: journal.Db,
    owner: []const u8,
    parent: []const u8 = "",
    workflow: NativeWorkflow,
    task: []const u8,
    kind: run_module.TaskKind = .code,
    name: []const u8 = "",
    model: []const u8 = "",
    effort: ?strategy.Effort = null,
    route_role: ?strategy.RouteRole = null,
    subagent_routes: []const strategy.RouteEntry = &.{},
    route_table: strategy.RouteTable = .empty,
    worktree: bool = false,
    group: []const u8 = "",
    rework_max: u32 = DEFAULT_REWORK_MAX,
    turn_budget: u32 = DEFAULT_TURN_BUDGET,
    review_scopes: []const ReviewScope = &.{},
    review_tip: []const u8 = "",
    verifier_command: []const u8 = "",
    sub_questions: []const []const u8 = &.{},
    open_decisions: []const []const u8 = &.{},
    /// Frozen tips that `integrate` merges; `lane_merge` uses its own lane tip.
    merge_tips: []const MergeTip = &.{},
    /// Decision D1: main delegated the publish step. Without it `integrate` and `lane_merge`
    /// stop at `ready` and never update `main`.
    publish_delegated: bool = false,
    source_revision: journal.SourceRevision = .latest,
    enqueued_commit: []const u8 = "",
    current_commit: []const u8 = "",
    now_ms: i64,
    callbacks: NativeCallbacks,
};

/// Resolved workflow definition: custom Lua overrides a native workflow of the same name.
pub const WorkflowDef = union(enum) {
    custom_lua: []const u8,
    native: NativeWorkflow,
};

/// Lookup hook for user-defined custom Lua workflows.
pub const CustomLookup = struct {
    ctx: *anyopaque,
    find: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,

    pub fn lookup(self: CustomLookup, name: []const u8) ?[]const u8 {
        return self.find(self.ctx, name);
    }
};

/// Selects a workflow by name: a custom Lua workflow overrides a native workflow of the same
/// name; when absent, falls back to `NativeWorkflow.parse(name)`.
pub fn select_workflow(name: []const u8, custom_lookup: ?CustomLookup) ?WorkflowDef {
    if (custom_lookup) |lookup| {
        if (lookup.lookup(name)) |code| {
            return .{ .custom_lua = code };
        }
    }
    if (NativeWorkflow.parse(name)) |builtin| {
        return .{ .native = builtin };
    }
    return null;
}

/// Maps a requested `TaskKind` to the matching durable journal `Verb`.
pub fn verb_for_kind(kind: run_module.TaskKind) journal.Verb {
    return switch (kind) {
        .code => .code,
        .fix => .fix,
        .review => .review,
        .investigate => .investigate,
        .design => .design,
        .docs => .docs,
        .integrate => .integrate,
        .eval => .eval,
        .summarize => .start,
    };
}

/// Replays a native workflow against `workflow_step` and returns a `runtime.Result`.
pub fn replay(gpa: Allocator, opts: Options) Allocator.Error!runtime.Result {
    var stepped = try step(gpa, opts);
    errdefer stepped.deinit(gpa);
    return stepped.into_runtime_result(gpa);
}

/// Replays a native workflow against `workflow_step` and returns a typed `StepResult`.
pub fn step(gpa: Allocator, opts: Options) Allocator.Error!StepResult {
    assert(opts.owner.len > 0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const steps = journal.journal_load(opts.db, arena, opts.owner) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "workflow journal load failed: {t}", .{err});
        return .{ .failed = msg };
    };

    const rev_check = runtime.check_source_revision(
        opts.db,
        arena,
        opts.owner,
        opts.source_revision,
        opts.enqueued_commit,
        opts.current_commit,
        opts.callbacks.ctx,
        opts.callbacks.current_revision,
    ) catch |err| {
        const msg = try std.fmt.allocPrint(
            gpa,
            "workflow source revision check failed: {t}",
            .{err},
        );
        return .{ .failed = msg };
    };
    switch (rev_check) {
        .ok => {},
        .changed, .missing_enqueued, .missing_current => {
            const detail = runtime.revision_refusal_message(rev_check);
            runtime.fail_open_step_on_revision_change(
                opts.db,
                arena,
                steps,
                detail,
                opts.now_ms,
            ) catch |err| {
                const msg = try std.fmt.allocPrint(
                    gpa,
                    "workflow journal_end failed: {t}",
                    .{err},
                );
                return .{ .failed = msg };
            };
            return .{ .done = .{ .blocked = .{
                .cause = .source_revision_changed,
                .detail = try gpa.dupe(u8, detail),
            } } };
        },
    }

    var runner: Runner = .{
        .gpa = gpa,
        .arena = arena,
        .opts = opts,
        .steps = steps,
    };
    return switch (opts.workflow) {
        .plain => runner.run_plain(),
        .solo => runner.run_solo(),
        .lane => native_lane.run(&runner),
        .lane_merge => native_integrate.run_lane_merge(&runner),
        .review => native_strategies.run_review(&runner),
        .review_panel => native_strategies.run_review_panel(&runner),
        .finding => native_strategies.run_finding(&runner),
        .finding_fan => runner.fan_in_guard(try native_strategies.run_finding_fan(&runner)),
        .design => native_strategies.run_design(&runner),
        .docs => native_strategies.run_docs(&runner),
        .integrate => native_integrate.run_integrate(&runner),
    };
}

/// Returns true when a journal row is a side-band `lane` steer or parent notice step.
pub fn is_steer_step(arena: Allocator, st: journal.Step) Allocator.Error!bool {
    if (st.verb != .decide) return false;
    const SteerProbe = struct {
        lane_steer: bool = false,
    };
    const parsed = std.json.parseFromSliceLeaky(
        SteerProbe,
        arena,
        st.input,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return parsed.lane_steer;
}

pub const ActiveRoute = struct {
    model: []const u8,
    effort: ?strategy.Effort,

    pub fn effort_name(route: ActiveRoute) []const u8 {
        return if (route.effort) |e| @tagName(e) else "";
    }
};

const WorkInput = struct {
    workflow: []const u8,
    kind: []const u8,
    task: []const u8,
    name: []const u8,
    model: []const u8,
    effort: []const u8 = "",
    base_branch: []const u8 = "",
    handoff: []const u8 = "",
    worktree: bool,
    group: []const u8,
    route_index: usize = 0,
    quota_wait: u32 = 0,
};

pub const WorkRecord = struct {
    child_id: []const u8 = "",
    state: []const u8 = "",
    report: []const u8 = "",
    result: []const u8 = "",
    @"error": []const u8 = "",
    branch: []const u8 = "",
    head: []const u8 = "",
    verdict: []const u8 = "",
    refused: []const u8 = "",
    end_cause: []const u8 = "",
    content_flagged: bool = false,
    reset_at_ms: ?i64 = null,
    answer: []const u8 = "",
};

pub const WorkEval = struct {
    child_id: []const u8,
    state: run_module.State,
    report: run_module.Report,
    result: []const u8,
    @"error": []const u8,
    branch: []const u8,
    head: []const u8,
    verdict: ?branch_ledger.Verdict = null,
    refused: []const u8,
    end_cause: run_module.EndCause,
    content_flagged: bool,
    reset_at_ms: ?i64,
    answer: []const u8,
};

const WipCommitInput = struct {
    workflow: []const u8,
    child_id: []const u8,
    branch: []const u8,
    head: []const u8,
    route_index: usize,
    quota_wait: u32,
};

const WipRecordStatus = enum {
    committed,
    clean,
    failed,
};

const WipCommitRecord = struct {
    status: []const u8 = "",
    branch: []const u8 = "",
    head: []const u8 = "",
    detail: []const u8 = "",
};

const WipCommitSaved = struct {
    branch: []const u8,
    head: []const u8,
};

pub const WipStepOutcome = union(enum) {
    ok: WipCommitSaved,
    blocked: Outcome,
    failed: []u8,
};

const SleepInput = struct {
    workflow: []const u8,
    child_id: []const u8,
    quota_wait: u32,
    reset_at_ms: ?i64 = null,
};

pub const SleepStepOutcome = union(enum) {
    done: void,
    wait: runtime.Wait,
    failed: []u8,
};

const CheckInput = struct {
    workflow: []const u8,
    child_id: []const u8,
    branch: []const u8,
    head: []const u8,
};

const CheckRecord = struct {
    status: []const u8 = "",
    cause: []const u8 = "",
    branch: []const u8 = "",
    dirty: bool = false,
    exit_code: i32 = 0,
    detail: []const u8 = "",
};

pub const StepAdvance = union(enum) {
    existing: journal.Step,
    created: journal.StepRef,
    failed: []u8,
};

pub const WorkStepOutcome = union(enum) {
    done: WorkEval,
    wait: runtime.Wait,
    failed: []u8,
};

pub const WorkLoopOutcome = union(enum) {
    done: WorkEval,
    blocked: Outcome,
    wait: runtime.Wait,
    failed: []u8,
};

pub const Runner = struct {
    gpa: Allocator,
    arena: Allocator,
    opts: Options,
    steps: []const journal.Step,
    cursor: usize = 0,

    fn route_count(r: *const Runner) usize {
        if (r.opts.subagent_routes.len > 0) return r.opts.subagent_routes.len;
        return 1;
    }

    fn route_at(r: *const Runner, index: usize) ActiveRoute {
        if (r.opts.subagent_routes.len > 0) {
            assert(index < r.opts.subagent_routes.len);
            const entry = r.opts.subagent_routes[index];
            return .{ .model = entry.model, .effort = entry.effort };
        }
        assert(index == 0);
        return .{ .model = r.opts.model, .effort = r.opts.effort };
    }

    fn run_plain(r: *Runner) Allocator.Error!StepResult {
        const work = switch (try r.run_work_with_fallback()) {
            .done => |w| w,
            .blocked => |b| return .{ .done = b },
            .wait => |w| return .{ .wait = w },
            .failed => |msg| return .{ .failed = msg },
        };
        return r.finish_work_only(work);
    }

    fn run_solo(r: *Runner) Allocator.Error!StepResult {
        const work = switch (try r.run_work_with_fallback()) {
            .done => |w| w,
            .blocked => |b| return .{ .done = b },
            .wait => |w| return .{ .wait = w },
            .failed => |msg| return .{ .failed = msg },
        };
        if (try r.blocked_from_work(work)) |blocked| {
            return .{ .done = blocked };
        }
        return r.run_check_step(work);
    }

    fn run_work_with_fallback(r: *Runner) Allocator.Error!WorkLoopOutcome {
        const routes_len = r.route_count();
        assert(routes_len > 0);
        const max_iterations = routes_len * (MAX_QUOTA_WAITS + 1);

        var route_index: usize = 0;
        var quota_waits: u32 = 0;
        var base_branch: []const u8 = "";
        var handoff: []const u8 = "";

        var iteration: usize = 0;
        while (iteration < max_iterations) : (iteration += 1) {
            const route = r.route_at(route_index);
            const work = switch (try r.run_work_step(
                route,
                route_index,
                quota_waits,
                base_branch,
                handoff,
            )) {
                .done => |w| w,
                .wait => |w| return .{ .wait = w },
                .failed => |msg| return .{ .failed = msg },
            };

            if (work.refused.len > 0 or !fallback_for_cause(work.end_cause, work.content_flagged)) {
                return .{ .done = work };
            }

            const wip = switch (try r.run_wip_commit_step(work, route_index, quota_waits)) {
                .ok => |saved| saved,
                .blocked => |outcome| return .{ .blocked = outcome },
                .failed => |msg| return .{ .failed = msg },
            };

            if (wip.branch.len > 0) {
                base_branch = wip.branch;
            } else if (work.branch.len > 0) {
                base_branch = work.branch;
            }
            if (work.answer.len > 0) {
                handoff = work.answer;
            }

            if (route_index + 1 < routes_len) {
                route_index += 1;
                continue;
            }

            if (quota_waits >= MAX_QUOTA_WAITS) {
                const detail = if (work.@"error".len > 0)
                    work.@"error"
                else if (work.result.len > 0)
                    work.result
                else
                    "all subagent routes exhausted after quota waits";
                return .{ .blocked = .{ .blocked = .{
                    .cause = .quota_exhausted,
                    .detail = try r.gpa.dupe(u8, detail),
                } } };
            }

            switch (try r.run_quota_sleep_step(work, quota_waits + 1)) {
                .done => {},
                .wait => |w| return .{ .wait = w },
                .failed => |msg| return .{ .failed = msg },
            }
            quota_waits += 1;
            route_index = 0;
        }
        unreachable;
    }

    fn finish_work_only(r: *Runner, work: WorkEval) Allocator.Error!StepResult {
        if (try r.blocked_from_work(work)) |blocked| {
            return .{ .done = blocked };
        }
        const summary = if (work.result.len > 0) work.result else "passed";
        return .{ .done = .{ .passed = try r.gpa.dupe(u8, summary) } };
    }

    /// The input of a journaled step, as far as the fan-in check reads it.
    const FanStepInput = struct { stage: []const u8 = "" };

    /// The stages whose members a fan joins: `finding_fan` gives each sub-question step this
    /// stage name.
    const FanMemberStage = enum { sub_question };

    /// Turns a passed fan into `fan_member_failed` when a member ended `done` and `pass` with
    /// no answer and no handoff body: the join had nothing from that member. Each member is
    /// terminal when a fan passes, so no run stays live behind the block.
    fn fan_in_guard(r: *Runner, result: StepResult) Allocator.Error!StepResult {
        var passed = result;
        switch (passed) {
            .wait, .failed => return result,
            .done => |outcome| switch (outcome) {
                .passed => {},
                .reviewed, .blocked => return result,
            },
        }
        errdefer passed.deinit(r.gpa);
        const steps = journal.journal_load(r.opts.db, r.arena, r.opts.owner) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal load failed: {t}", .{err});
            passed.deinit(r.gpa);
            return .{ .failed = msg };
        };
        // `journal_load` gives at most `journal.STEPS_MAX` steps.
        for (steps) |st| {
            if (st.state != .done) continue;
            const input = std.json.parseFromSliceLeaky(FanStepInput, r.arena, st.input, .{
                .ignore_unknown_fields = true,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (std.meta.stringToEnum(FanMemberStage, input.stage) == null) continue;
            const eval = r.decode_work_record(st.result orelse "{}") catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadRecord => continue,
            };
            if (eval.state != .done or eval.report != .pass) continue;
            if (eval.answer.len > 0) continue;
            const body = try runtime.child_body(r.opts.db, r.arena, eval.child_id, eval.result);
            if (body.len > 0) continue;
            const detail = try std.fmt.allocPrint(
                r.gpa,
                "fan member {s} completed with an empty handoff body",
                .{eval.child_id},
            );
            passed.deinit(r.gpa);
            return .{ .done = .{ .blocked = .{ .cause = .fan_member_failed, .detail = detail } } };
        }
        return passed;
    }

    fn blocked_from_work(r: *Runner, work: WorkEval) Allocator.Error!?Outcome {
        if (work.refused.len > 0) {
            return .{ .blocked = .{
                .cause = .refused,
                .detail = try r.gpa.dupe(u8, work.refused),
            } };
        }
        switch (work.state) {
            .done => {},
            .failed, .cancelled, .died, .queued, .running, .sleeping => {
                const detail = if (work.@"error".len > 0)
                    work.@"error"
                else if (work.result.len > 0)
                    work.result
                else
                    @tagName(work.state);
                return .{ .blocked = .{
                    .cause = .subagent_failed,
                    .detail = try r.gpa.dupe(u8, detail),
                } };
            },
        }
        return switch (work.report) {
            .pass => null,
            .issues, .blocked, .none => blk: {
                const detail = if (work.result.len > 0)
                    work.result
                else if (work.@"error".len > 0)
                    work.@"error"
                else
                    @tagName(work.report);
                break :blk .{ .blocked = .{
                    .cause = .subagent_issues,
                    .detail = try r.gpa.dupe(u8, detail),
                } };
            },
        };
    }

    pub fn advance_step(
        r: *Runner,
        verb: journal.Verb,
        input_json: []const u8,
    ) Allocator.Error!StepAdvance {
        while (r.cursor < r.steps.len and try is_steer_step(r.arena, r.steps[r.cursor])) {
            r.cursor += 1;
        }
        var hash_buf: [16]u8 = undefined;
        const args_hash = journal.hash_args(input_json, &hash_buf);
        const step_n: u32 = @intCast(r.cursor + 1);

        if (r.cursor < r.steps.len) {
            const existing = r.steps[r.cursor];
            if (existing.verb != verb or !std.mem.eql(u8, existing.args_hash, args_hash)) {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow: the replay diverged at step {d}: " ++
                        "the journal has {s} and the program called {s}",
                    .{ step_n, @tagName(existing.verb), @tagName(verb) },
                );
                return .{ .failed = msg };
            }
            r.cursor += 1;
            return .{ .existing = existing };
        }

        const ref = journal.journal_begin(
            r.opts.db,
            r.opts.owner,
            verb,
            input_json,
            r.opts.now_ms,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.gpa,
                "workflow journal_begin failed: {t}",
                .{err},
            );
            return .{ .failed = msg };
        };
        return .{ .created = ref };
    }

    pub const GuardedRetry = union(enum) {
        retried: u32,
        failed: []u8,
    };

    /// Retries an open native step via `journal.journal_retry_guarded`. Refuses retry when a side
    /// effect was recorded and `safe_to_repeat` is false, failing the step once with
    /// `Cause.failed_after_side_effect`.
    pub fn retry_guarded_step(
        r: *Runner,
        ref: journal.StepRef,
        step_label: []const u8,
    ) Allocator.Error!GuardedRetry {
        const res = journal.journal_retry_guarded(
            r.opts.db,
            ref,
            runtime.MAX_ATTEMPTS,
            r.opts.now_ms,
        ) catch |err| {
            return .{ .failed = try std.fmt.allocPrint(
                r.gpa,
                "workflow journal_retry_guarded failed: {t}",
                .{err},
            ) };
        };
        return switch (res) {
            .retried => |attempt| .{ .retried = attempt },
            .failed_after_side_effect => |kind| blk: {
                const detail = try std.fmt.allocPrint(
                    r.arena,
                    "{s} failed after recorded side effect ({s}); " ++
                        "set safe_to_repeat=true to allow retry",
                    .{ step_label, kind.to_sql() },
                );
                const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
                    .ok = false,
                    .cause = @tagName(journal.Cause.failed_after_side_effect),
                    .side_effect = kind.to_sql(),
                    .@"error" = detail,
                }, .{});
                journal.journal_end(r.opts.db, ref, .{
                    .failed = .{ .cause = .failed_after_side_effect, .result = fail_json },
                }, r.opts.now_ms) catch |err| {
                    return .{ .failed = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_end failed: {t}",
                        .{err},
                    ) };
                };
                break :blk .{ .failed = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow: {s}",
                    .{detail},
                ) };
            },
            .exhausted => blk: {
                const detail = try std.fmt.allocPrint(
                    r.arena,
                    "{s} exceeded max attempts after host restart",
                    .{step_label},
                );
                const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
                    .ok = false,
                    .@"error" = detail,
                }, .{});
                journal.journal_end(r.opts.db, ref, .{
                    .failed = .{ .cause = .host_restart, .result = fail_json },
                }, r.opts.now_ms) catch |err| {
                    return .{ .failed = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_end failed: {t}",
                        .{err},
                    ) };
                };
                break :blk .{ .failed = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow: {s}",
                    .{detail},
                ) };
            },
        };
    }

    fn run_work_step(
        r: *Runner,
        route: ActiveRoute,
        route_index: usize,
        quota_wait: u32,
        base_branch: []const u8,
        handoff: []const u8,
    ) Allocator.Error!WorkStepOutcome {
        const verb = verb_for_kind(r.opts.kind);
        const input_json = try std.json.Stringify.valueAlloc(r.arena, WorkInput{
            .workflow = @tagName(r.opts.workflow),
            .kind = @tagName(r.opts.kind),
            .task = r.opts.task,
            .name = r.opts.name,
            .model = route.model,
            .effort = route.effort_name(),
            .base_branch = base_branch,
            .handoff = handoff,
            .worktree = r.opts.worktree,
            .group = r.opts.group,
            .route_index = route_index,
            .quota_wait = quota_wait,
        }, .{});

        const advance = try r.advance_step(verb, input_json);
        const StepInfo = struct { journal.StepRef, u32, []const u8 };
        const ref, const attempt, const recorded_child = @as(StepInfo, switch (advance) {
            .failed => |msg| return .{ .failed = msg },
            .existing => |st| switch (st.state) {
                .done, .failed => {
                    const parsed = r.decode_work_record(st.result orelse "{}") catch {
                        const msg = try r.gpa.dupe(
                            u8,
                            "workflow: invalid journaled work step record",
                        );
                        return .{ .failed = msg };
                    };
                    return .{ .done = parsed };
                },
                .pending, .running => .{
                    .{ .run = r.opts.owner, .n = st.n },
                    st.attempt,
                    st.child,
                },
            },
            .created => |created| .{ created, 1, "" },
        });

        var req_buf: [48]u8 = undefined;
        const req_id = std.fmt.bufPrint(&req_buf, "wf.{d}.{d}", .{ ref.n, attempt }) catch
            unreachable;

        var id_buf: [19]u8 = undefined;
        const derived_id = run_module.request_run_id(&id_buf, r.opts.owner, req_id);

        const child_id: []const u8, const initial_status: ?runtime.ChildStatus =
            if (recorded_child.len > 0)
                .{ recorded_child, null }
            else switch (try r.ensure_child_started(
                ref,
                derived_id,
                req_id,
                input_json,
                route,
                base_branch,
                handoff,
            )) {
                .started => |s| .{ s.child_id, s.status },
                .refused => |work_eval| return .{ .done = work_eval },
                .failed => |msg| return .{ .failed = msg },
            };

        const status = initial_status orelse blk: {
            const looked = r.opts.callbacks.lookup_child(
                r.opts.callbacks.ctx,
                r.arena,
                child_id,
            ) catch |err| {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow lookup_child failed: {t}",
                    .{err},
                );
                return .{ .failed = msg };
            };
            break :blk looked orelse {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow: child run {s} was not found",
                    .{child_id},
                );
                return .{ .failed = msg };
            };
        };

        if (status.state.live()) {
            return .{ .wait = .{
                .kind = .subagent,
                .arg = try r.gpa.dupe(u8, child_id),
                .until_ms = 0,
            } };
        }

        const body = try runtime.child_body(r.opts.db, r.arena, status.id, status.result);
        const record: WorkRecord = .{
            .child_id = status.id,
            .state = @tagName(status.state),
            .report = @tagName(status.status),
            .result = body,
            .@"error" = status.@"error",
            .branch = status.branch,
            .head = status.head,
            .verdict = if (status.verdict) |v| @tagName(v) else "",
            .end_cause = @tagName(status.end_cause),
            .content_flagged = status.content_flagged,
            .reset_at_ms = status.reset_at_ms,
            .answer = status.answer,
        };
        const record_json = try std.json.Stringify.valueAlloc(r.arena, record, .{});
        const journal_outcome: journal.Outcome = switch (status.state) {
            .done => .{ .done = record_json },
            .failed, .cancelled, .died, .queued, .running, .sleeping => .{
                .failed = .{ .cause = .child_failed, .result = record_json },
            },
        };
        journal.journal_end(r.opts.db, ref, journal_outcome, r.opts.now_ms) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
            return .{ .failed = msg };
        };

        return .{ .done = .{
            .child_id = status.id,
            .state = status.state,
            .report = status.status,
            .result = body,
            .@"error" = status.@"error",
            .branch = status.branch,
            .head = status.head,
            .verdict = status.verdict,
            .refused = "",
            .end_cause = status.end_cause,
            .content_flagged = status.content_flagged,
            .reset_at_ms = status.reset_at_ms,
            .answer = status.answer,
        } };
    }

    const EnsureChildResult = union(enum) {
        started: struct {
            child_id: []const u8,
            status: ?runtime.ChildStatus,
        },
        refused: WorkEval,
        failed: []u8,
    };

    fn ensure_child_started(
        r: *Runner,
        ref: journal.StepRef,
        derived_id: []const u8,
        req_id: []const u8,
        input_json: []const u8,
        route: ActiveRoute,
        base_branch: []const u8,
        handoff: []const u8,
    ) Allocator.Error!EnsureChildResult {
        // Recover cleanly when a crash occurred after `start_child` returned and before
        // `journal_child` committed: look up the deterministic run id first.
        const existing = r.opts.callbacks.lookup_child(
            r.opts.callbacks.ctx,
            r.arena,
            derived_id,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow lookup_child failed: {t}", .{err});
            return .{ .failed = msg };
        };
        if (existing) |st| {
            journal.journal_child(r.opts.db, ref, st.id) catch |err| {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow journal_child failed: {t}",
                    .{err},
                );
                return .{ .failed = msg };
            };
            return .{ .started = .{ .child_id = st.id, .status = st } };
        }

        const start_res = r.opts.callbacks.start_child(r.opts.callbacks.ctx, r.arena, .{
            .id = derived_id,
            .request_id = req_id,
            .args_json = input_json,
            .task = r.opts.task,
            .kind = r.opts.kind,
            .name = r.opts.name,
            .model = route.model,
            .effort = route.effort,
            .base_branch = base_branch,
            .handoff = handoff,
            .worktree = r.opts.worktree,
            .group = r.opts.group,
        }) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow start_child failed: {t}", .{err});
            return .{ .failed = msg };
        };

        const started_id = switch (start_res) {
            .ok => |id| id,
            .refused => |why| {
                const record_json = try std.json.Stringify.valueAlloc(r.arena, WorkRecord{
                    .child_id = derived_id,
                    .state = @tagName(run_module.State.failed),
                    .report = @tagName(run_module.Report.none),
                    .refused = why,
                    .end_cause = @tagName(run_module.EndCause.none),
                }, .{});
                journal.journal_end(r.opts.db, ref, .{
                    .failed = .{ .cause = .refused, .result = record_json },
                }, r.opts.now_ms) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_end failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
                return .{ .refused = .{
                    .child_id = derived_id,
                    .state = .failed,
                    .report = .none,
                    .result = "",
                    .@"error" = "",
                    .branch = "",
                    .head = "",
                    .refused = why,
                    .end_cause = .none,
                    .content_flagged = false,
                    .reset_at_ms = null,
                    .answer = "",
                } };
            },
        };

        journal.journal_child(r.opts.db, ref, started_id) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_child failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .{ .started = .{ .child_id = started_id, .status = null } };
    }

    pub fn decode_work_record(
        r: *Runner,
        raw: []const u8,
    ) error{ OutOfMemory, BadRecord }!WorkEval {
        const rec = std.json.parseFromSliceLeaky(
            WorkRecord,
            r.arena,
            raw,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadRecord,
        };
        const state = std.meta.stringToEnum(run_module.State, rec.state) orelse
            return error.BadRecord;
        const report = std.meta.stringToEnum(run_module.Report, rec.report) orelse
            return error.BadRecord;
        const verdict: ?branch_ledger.Verdict = if (rec.verdict.len == 0)
            null
        else
            branch_ledger.Verdict.parse(rec.verdict) catch return error.BadRecord;
        const end_cause: run_module.EndCause = if (rec.end_cause.len == 0)
            .none
        else
            std.meta.stringToEnum(run_module.EndCause, rec.end_cause) orelse
                return error.BadRecord;
        return .{
            .child_id = rec.child_id,
            .state = state,
            .report = report,
            .result = rec.result,
            .@"error" = rec.@"error",
            .branch = rec.branch,
            .head = rec.head,
            .verdict = verdict,
            .refused = rec.refused,
            .end_cause = end_cause,
            .content_flagged = rec.content_flagged,
            .reset_at_ms = rec.reset_at_ms,
            .answer = rec.answer,
        };
    }

    pub fn run_wip_commit_step(
        r: *Runner,
        work: WorkEval,
        route_index: usize,
        quota_wait: u32,
    ) Allocator.Error!WipStepOutcome {
        const input_json = try std.json.Stringify.valueAlloc(r.arena, WipCommitInput{
            .workflow = @tagName(r.opts.workflow),
            .child_id = work.child_id,
            .branch = work.branch,
            .head = work.head,
            .route_index = route_index,
            .quota_wait = quota_wait,
        }, .{});

        const advance = try r.advance_step(.handoff, input_json);
        const ref: journal.StepRef = switch (advance) {
            .failed => |msg| return .{ .failed = msg },
            .existing => |st| switch (st.state) {
                .done, .failed => return r.outcome_from_wip_record(st.result orelse "{}"),
                .pending, .running => blk: {
                    const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                    switch (try r.retry_guarded_step(step_ref, "wip commit step")) {
                        .retried => {},
                        .failed => |msg| return .{ .failed = msg },
                    }
                    break :blk step_ref;
                },
            },
            .created => |created| created,
        };

        const commit_fn = r.opts.callbacks.commit_wip orelse {
            return r.finish_wip_blocked(ref, "commit_wip callback is required for route fallback");
        };
        const target: CheckTarget = .{
            .child_id = work.child_id,
            .branch = work.branch,
            .head = work.head,
        };
        const wip_res = commit_fn(
            r.opts.callbacks.effective_tree_ctx(),
            r.arena,
            target,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.arena,
                "workflow commit_wip failed: {t}",
                .{err},
            );
            const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
                .ok = false,
                .@"error" = msg,
            }, .{});
            journal.journal_end(r.opts.db, ref, .{
                .failed = .{ .cause = .@"error", .result = fail_json },
            }, r.opts.now_ms) catch |jerr| {
                std.log.warn("workflow: journal_end on wip commit error failed: {t}", .{jerr});
            };
            return .{ .failed = try r.gpa.dupe(u8, msg) };
        };

        return switch (wip_res) {
            .committed => |c| r.finish_wip_saved(ref, .committed, c.branch, c.head),
            .clean => |c| r.finish_wip_saved(ref, .clean, c.branch, c.head),
            .failed => |why| r.finish_wip_blocked(
                ref,
                if (why.len > 0) why else "wip commit failed",
            ),
        };
    }

    fn finish_wip_saved(
        r: *Runner,
        ref: journal.StepRef,
        status: WipRecordStatus,
        branch: []const u8,
        head: []const u8,
    ) Allocator.Error!WipStepOutcome {
        const record_json = try std.json.Stringify.valueAlloc(r.arena, WipCommitRecord{
            .status = @tagName(status),
            .branch = branch,
            .head = head,
        }, .{});
        journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .{ .ok = .{ .branch = branch, .head = head } };
    }

    fn finish_wip_blocked(
        r: *Runner,
        ref: journal.StepRef,
        detail: []const u8,
    ) Allocator.Error!WipStepOutcome {
        const record_json = try std.json.Stringify.valueAlloc(r.arena, WipCommitRecord{
            .status = @tagName(WipRecordStatus.failed),
            .detail = detail,
        }, .{});
        journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .{ .blocked = .{ .blocked = .{
            .cause = .wip_commit_failed,
            .detail = try r.gpa.dupe(u8, detail),
        } } };
    }

    fn outcome_from_wip_record(r: *Runner, raw: []const u8) Allocator.Error!WipStepOutcome {
        const WireWip = struct {
            status: []const u8 = "",
            branch: []const u8 = "",
            head: []const u8 = "",
            detail: []const u8 = "",
            @"error": []const u8 = "",
        };
        const rec = std.json.parseFromSliceLeaky(
            WireWip,
            r.arena,
            raw,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: invalid journaled wip commit record",
                ) };
            },
        };
        if (rec.status.len == 0 and rec.@"error".len > 0) {
            return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
        }
        const status = std.meta.stringToEnum(WipRecordStatus, rec.status) orelse {
            return .{ .failed = try r.gpa.dupe(
                u8,
                "workflow: unknown journaled wip commit status",
            ) };
        };
        return switch (status) {
            .committed, .clean => .{ .ok = .{ .branch = rec.branch, .head = rec.head } },
            .failed => .{ .blocked = .{ .blocked = .{
                .cause = .wip_commit_failed,
                .detail = try r.gpa.dupe(
                    u8,
                    if (rec.detail.len > 0) rec.detail else "wip commit failed",
                ),
            } } },
        };
    }

    pub fn run_quota_sleep_step(
        r: *Runner,
        work: WorkEval,
        quota_wait: u32,
    ) Allocator.Error!SleepStepOutcome {
        const input_json = try std.json.Stringify.valueAlloc(r.arena, SleepInput{
            .workflow = @tagName(r.opts.workflow),
            .child_id = work.child_id,
            .quota_wait = quota_wait,
            .reset_at_ms = work.reset_at_ms,
        }, .{});

        const advance = try r.advance_step(.sleep, input_json);
        const StepTimer = struct { journal.StepRef, i64 };
        const ref, const created_ms = @as(StepTimer, switch (advance) {
            .failed => |msg| return .{ .failed = msg },
            .existing => |st| switch (st.state) {
                .done, .failed => return .done,
                .pending, .running => .{ .{ .run = r.opts.owner, .n = st.n }, st.created },
            },
            .created => |created| .{ created, r.opts.now_ms },
        });

        const until_ms: i64 = if (work.reset_at_ms) |reset_ms|
            (if (reset_ms > created_ms) reset_ms else created_ms + DEFAULT_QUOTA_BACKOFF_MS)
        else
            created_ms + DEFAULT_QUOTA_BACKOFF_MS;

        if (r.opts.now_ms < until_ms) {
            return .{ .wait = .{
                .kind = .timer,
                .arg = try r.gpa.dupe(u8, ""),
                .until_ms = until_ms,
            } };
        }

        const result_json = try std.fmt.allocPrint(
            r.arena,
            "{{\"ok\":true,\"until_ms\":{d}}}",
            .{until_ms},
        );
        journal.journal_end(r.opts.db, ref, .{ .done = result_json }, r.opts.now_ms) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .done;
    }

    fn run_check_step(r: *Runner, work: WorkEval) Allocator.Error!StepResult {
        const input_json = try std.json.Stringify.valueAlloc(r.arena, CheckInput{
            .workflow = @tagName(r.opts.workflow),
            .child_id = work.child_id,
            .branch = work.branch,
            .head = work.head,
        }, .{});

        const advance = try r.advance_step(.check, input_json);
        const ref: journal.StepRef = switch (advance) {
            .failed => |msg| return .{ .failed = msg },
            .existing => |st| switch (st.state) {
                .done, .failed => return r.outcome_from_check_record(st.result orelse "{}"),
                .pending, .running => blk: {
                    const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                    switch (try r.retry_guarded_step(step_ref, "check step")) {
                        .retried => {},
                        .failed => |msg| return .{ .failed = msg },
                    }
                    break :blk step_ref;
                },
            },
            .created => |created| created,
        };

        const inspect_fn = r.opts.callbacks.inspect_tree orelse {
            return r.fail_check_step(ref, "workflow: inspect_tree callback is required");
        };
        const target: CheckTarget = .{
            .child_id = work.child_id,
            .branch = work.branch,
            .head = work.head,
        };
        const tree_ctx = r.opts.callbacks.effective_tree_ctx();
        const tree = inspect_fn(tree_ctx, r.arena, target) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.arena,
                "workflow inspect_tree failed: {t}",
                .{err},
            );
            return r.fail_check_step(ref, msg);
        };

        if (tree.dirty) {
            return r.finish_check_blocked(
                ref,
                tree,
                .dirty_tree,
                0,
                "worktree has uncommitted changes",
            );
        }
        if (tree.on_main_branch()) {
            const detail = try std.fmt.allocPrint(
                r.arena,
                "refusing to run checks on protected branch {s}",
                .{tree.branch},
            );
            return r.finish_check_blocked(ref, tree, .main_branch, 0, detail);
        }

        const check_res: CheckResult = if (r.opts.callbacks.run_check) |check_fn|
            check_fn(tree_ctx, r.arena, target) catch |err| {
                const msg = try std.fmt.allocPrint(
                    r.arena,
                    "workflow run_check failed: {t}",
                    .{err},
                );
                return r.fail_check_step(ref, msg);
            }
        else
            .missing_config;

        return switch (check_res) {
            .missing_config => r.finish_check_blocked(
                ref,
                tree,
                .no_checks,
                0,
                "no project check command configured",
            ),
            .failed => |f| blk: {
                const detail = if (f.output.len > 0)
                    f.output
                else
                    try std.fmt.allocPrint(
                        r.arena,
                        "check failed with exit code {d}",
                        .{f.exit_code},
                    );
                break :blk r.finish_check_blocked(ref, tree, .check_failed, f.exit_code, detail);
            },
            .passed => blk: {
                const summary = if (work.result.len > 0) work.result else "passed";
                const record_json = try std.json.Stringify.valueAlloc(r.arena, CheckRecord{
                    .status = @tagName(OutcomeTag.passed),
                    .branch = tree.branch,
                    .dirty = false,
                    .detail = summary,
                }, .{});
                journal.journal_end(
                    r.opts.db,
                    ref,
                    .{ .done = record_json },
                    r.opts.now_ms,
                ) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_end failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
                break :blk .{ .done = .{ .passed = try r.gpa.dupe(u8, summary) } };
            },
        };
    }

    fn finish_check_blocked(
        r: *Runner,
        ref: journal.StepRef,
        tree: TreeState,
        cause: BlockCause,
        exit_code: i32,
        detail: []const u8,
    ) Allocator.Error!StepResult {
        const record_json = try std.json.Stringify.valueAlloc(r.arena, CheckRecord{
            .status = @tagName(OutcomeTag.blocked),
            .cause = @tagName(cause),
            .branch = tree.branch,
            .dirty = tree.dirty,
            .exit_code = exit_code,
            .detail = detail,
        }, .{});
        journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .{ .done = .{ .blocked = .{
            .cause = cause,
            .detail = try r.gpa.dupe(u8, detail),
        } } };
    }

    fn fail_check_step(
        r: *Runner,
        ref: journal.StepRef,
        message: []const u8,
    ) Allocator.Error!StepResult {
        const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
            .ok = false,
            .@"error" = message,
        }, .{});
        journal.journal_end(r.opts.db, ref, .{
            .failed = .{ .cause = .@"error", .result = fail_json },
        }, r.opts.now_ms) catch |err| {
            std.log.warn("workflow: journal_end on check error failed: {t}", .{err});
        };
        return .{ .failed = try r.gpa.dupe(u8, message) };
    }

    fn outcome_from_check_record(r: *Runner, raw: []const u8) Allocator.Error!StepResult {
        const WireCheck = struct {
            status: []const u8 = "",
            cause: []const u8 = "",
            detail: []const u8 = "",
            @"error": []const u8 = "",
        };
        const rec = std.json.parseFromSliceLeaky(
            WireCheck,
            r.arena,
            raw,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: invalid journaled check step record",
                ) };
            },
        };
        if (rec.status.len == 0 and rec.@"error".len > 0) {
            return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
        }
        const tag = std.meta.stringToEnum(OutcomeTag, rec.status) orelse {
            return .{ .failed = try r.gpa.dupe(
                u8,
                "workflow: unknown journaled check step status",
            ) };
        };
        return switch (tag) {
            .passed => .{ .done = .{ .passed = try r.gpa.dupe(u8, rec.detail) } },
            .reviewed => .{ .failed = try r.gpa.dupe(
                u8,
                "workflow: unexpected reviewed status in check step record",
            ) },
            .blocked => blk: {
                const cause = std.meta.stringToEnum(BlockCause, rec.cause) orelse {
                    return .{ .failed = try r.gpa.dupe(
                        u8,
                        "workflow: unknown journaled check block cause",
                    ) };
                };
                break :blk .{ .done = .{ .blocked = .{
                    .cause = cause,
                    .detail = try r.gpa.dupe(u8, rec.detail),
                } } };
            },
        };
    }
};
