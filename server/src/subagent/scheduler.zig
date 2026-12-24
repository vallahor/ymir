//! The scheduler runs what the actor decides. It feeds one message at a time to
//! `Actor.receive` and runs each effect: it writes the run row, starts and ends runners,
//! starts worktree preparation off the request path, and tells a parent that a run ended.
//!
//! A waiting run has no process: when its wait ends, the actor queues it and the scheduler
//! starts a new runner from the run's session.
//!
//! Every outside effect goes through an interface given to `init`, so tests pass fakes.

const Scheduler = @This();

const std = @import("std");
const coord_prompts = @import("../prompts/coordination.zig").scheduler;
const assert = std.debug.assert;
const clock_module = @import("../clock.zig");
const run_module = @import("run.zig");
const actor_module = @import("actor.zig");
const db_module = @import("db.zig");
const limit_module = @import("limit.zig");
const limits_module = @import("limits.zig");
const cleanup_module = @import("cleanup.zig");
const commitments = @import("commitments.zig");
const protocol = @import("../wire/protocol.zig");
const sources = @import("../search/sources.zig");
const git_exec = @import("git_exec.zig");
const git_facts = @import("git_facts.zig");
const branch_ledger = @import("branch_ledger.zig");
const progress = @import("progress.zig");
const sqlite = @import("sqlite");
const store = @import("../store/store.zig");
const red_green = @import("red_green.zig");
const Status = @import("status.zig");
const typed_wait = @import("typed_wait.zig");
const planner = @import("planner.zig");
const credential_pool = @import("../providers/credential_pool.zig");
const thinking_module = @import("../agent/thinking.zig");
const prices = @import("../spend/prices.zig");
const strategy_module = @import("strategy.zig");
const workflow_journal = @import("../workflow/journal.zig");
const project_workflows = @import("../workflow/project_workflows.zig");
const workflow_contract = @import("../workflow/contract.zig");
const workflow_runtime = @import("../workflow/runtime.zig");
const workflow_cleanup = @import("../workflow/cleanup.zig");
const workflow_return_format = @import("../workflow/return_format.zig");
const workflow_specializations = @import("../workflow/specializations.zig");
const prompt_files = @import("../prompts/overrides.zig");
const session_module = @import("../session/session.zig");
const plugin_consent = @import("../plugin/consent.zig");
const handoff_module = @import("handoff.zig");
const Coordinator = @import("tools.zig");
const requests_module = @import("requests.zig");

const Actor = actor_module;
const Msg = actor_module.Msg;
const Effect = actor_module.Effect;
const Effects = actor_module.Effects;
const Run = run_module.Run;
const Db = db_module.Db;

gpa: std.mem.Allocator,
actor: Actor,
db: Db,
clock: clock_module.Clock,
options: Options,
/// Resumes of runs that a cleanup check held when they came; each goes when the check
/// lets the run go (`resume_release`). The texts are owned by `gpa`.
resumes_held: std.ArrayList(HeldResume) = .empty,
/// The reasons of the last start that a limit refused (`error.LimitRefused`).
refused_buffer: [limit_module.REASON_BYTES_MAX]u8 = undefined,
refused_len: u32 = 0,
/// The arena of the limit calls of usage events, kept from one event to the next: a fresh
/// arena takes each of its blocks from `gpa` again at every model call.
usage_arena: std.heap.ArenaAllocator,
/// A usage event uses `usage_arena` now; a nested one takes its own arena.
usage_arena_busy: bool = false,
/// The wall time of the next adoption check (`ADOPT_CHECK_MS`).
adopt_at_ms: i64 = 0,
/// The user's limits were read from project.db once (`limits_step`).
limits_loaded: bool = false,
/// Cached read-only handle to `<state_root>/global.db` for slot-label lookups.
slot_lookup_db: ?sqlite.Db = null,
/// Count of `slot_lookup_db` opens across the scheduler's lifetime.
slot_lookup_opens: u32 = 0,
/// The arena backing `actor.config.trees` from `limits_step`.
trees_arena: std.heap.ArenaAllocator,
/// Wall time of the last planner.db check for tree limits (`PLAN_CHECK_MS`).
plans_at_ms: i64 = 0,
/// How long the connection waits for a held project.db lock, except in the writes of a tick.
busy_ms: u31 = store.BUSY_TIMEOUT_MS,
/// Depth of active `TICK_BUSY_MS` overrides so nested calls restore `busy_ms` only at the top.
tick_busy_depth: u32 = 0,
/// Bounded FIFO queue of ended runs whose project.db writes hit SQLITE_BUSY under `TICK_BUSY_MS`.
pending_ends: std.ArrayList(PendingEnd) = .empty,
/// Run index whose `.persist` effect just failed with `error.Busy` in the current effect batch.
persist_busy_run: ?u32 = null,
/// True during `send(.tick)` after `flush_pending_ends(.due)` has already attempted this tick.
tick_flushed_pending: bool = false,
/// True during `deinit()` so shutdown flushes DB rows without waking or spawning parents.
shutting_down: bool = false,
/// Active yielded inline stages keyed by workflow run id. Owned by `gpa`.
inline_stages: std.ArrayList(ActiveInlineStage) = .empty,
/// Solo actor bindings for `inline_background` workflows. Owned by `gpa`.
inline_solo_actors: std.ArrayList(InlineSoloBinding) = .empty,

pub const ActiveInlineStage = struct {
    workflow_id: []u8,
    stage: workflow_runtime.InlineStage,
    plan_step: u32 = 0,

    pub fn deinit(self: *ActiveInlineStage, gpa: std.mem.Allocator) void {
        gpa.free(self.workflow_id);
        self.stage.deinit(gpa);
        self.* = undefined;
    }
};

pub const InlineSoloBinding = struct {
    workflow_id: []u8,
    solo_id: []u8,

    pub fn deinit(self: *InlineSoloBinding, gpa: std.mem.Allocator) void {
        gpa.free(self.workflow_id);
        gpa.free(self.solo_id);
        self.* = undefined;
    }
};

pub const InlineDeliverError = error{
    NotFound,
    WorkflowNotLive,
    NotOwner,
    NoOpenStage,
    VerbMismatch,
} || Error || workflow_runtime.DeliverError;

pub const InlineDeliverResult = union(enum) {
    stage: workflow_runtime.InlineStage,
    done: []u8,
    failed: []u8,
    waiting,

    pub fn deinit(self: *InlineDeliverResult, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .stage => |*st| st.deinit(gpa),
            .done => |s| gpa.free(s),
            .failed => |s| gpa.free(s),
            .waiting => {},
        }
        self.* = undefined;
    }
};

/// Starts and ends runner processes.
pub const Runners = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Starts a runner for `run` from its session (`resume_text` or the task is its
        /// prompt). A start that fails is reported later as `exited` or a failed turn.
        spawn: *const fn (context: *anyopaque, run: *const Run) void,
        kill: *const fn (context: *anyopaque, run: *const Run) void,
    };

    fn spawn(runners: Runners, run: *const Run) void {
        runners.vtable.spawn(runners.context, run);
    }

    fn kill(runners: Runners, run: *const Run) void {
        runners.vtable.kill(runners.context, run);
    }
};

/// Prepares a worktree off the request path; the outcome comes back later as `prepared`.
pub const Preparer = struct {
    context: *anyopaque,
    begin_fn: *const fn (context: *anyopaque, index: u32, run: *const Run) void,

    fn begin(preparer: Preparer, index: u32, run: *const Run) void {
        preparer.begin_fn(preparer.context, index, run);
    }
};

/// Wakes the readers of `who` after a row for them was committed (the bell).
pub const Ring = struct {
    context: *anyopaque,
    ring_fn: *const fn (context: *anyopaque, who: []const u8) void,

    fn ring(r: Ring, who: []const u8) void {
        r.ring_fn(r.context, who);
    }
};

/// Sends a run's change to the subscribers of its root session `session` (the wire). The run
/// lives for the call only.
pub const UpdateSink = struct {
    context: *anyopaque,
    publish_fn: *const fn (context: *anyopaque, run: *const Run, session: []const u8) void,

    fn publish(sink: UpdateSink, run: *const Run, session: []const u8) void {
        sink.publish_fn(sink.context, run, session);
    }
};

/// Measures the tool process tree of a running run for its long running checks: the CPU time
/// of the runner's descendants, in the OS's own unit; null: not measured.
pub const Probe = struct {
    context: *anyopaque,
    cpu_fn: *const fn (context: *anyopaque, run: *const Run) ?u64,

    fn cpu(probe: Probe, run: *const Run) ?u64 {
        return probe.cpu_fn(probe.context, run);
    }
};

/// Maximum automatic failover rotations for a single subagent run.
pub const FAILOVER_ROTATIONS_MAX: u8 = 8;

/// Optional resolver returning a workflow's high-level routing intent for a subagent run.
/// Never touches raw API keys or slot IDs.
pub const RoutingIntentResolver = struct {
    context: *anyopaque,
    resolve_fn: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        run: *const Run,
    ) error{OutOfMemory}!?credential_pool.RoutingIntent,

    pub fn resolve(
        resolver: RoutingIntentResolver,
        arena: std.mem.Allocator,
        run: *const Run,
    ) error{OutOfMemory}!?credential_pool.RoutingIntent {
        return resolver.resolve_fn(resolver.context, arena, run);
    }
};

/// Optional automatic overnight failover configuration for `.login` and `.quota` failures.
pub const Failover = struct {
    pool: *credential_pool.CredentialPool,
    policy: *const credential_pool.SettingsRoutingPolicy,
    /// Optional default batch for subagents without a workflow routing intent.
    default_batch: []const u8 = "",
    /// Optional per-run workflow routing intent resolver (clamped by `policy.safety_cap`).
    routing_intent: ?RoutingIntentResolver = null,
    /// Maximum automatic model/effort rotations for one subagent run.
    max_rotations: u8 = FAILOVER_ROTATIONS_MAX,
};

/// Resolves the current git revision for workflow `source_revision = .pinned` checks.
pub const RevisionResolver = struct {
    context: *anyopaque,
    resolve_fn: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        cwd: []const u8,
    ) error{OutOfMemory}!?[]const u8,
};

/// Reports whether this host is the only live scheduler serving `project.db`.
/// When another live host shares `project.db`, periodic and on-demand adoption skip
/// live rows owned by the peer host so two hosts never race on the same subagent.
pub const AloneCheck = struct {
    context: *const anyopaque,
    alone_fn: *const fn (context: *const anyopaque) bool,

    pub fn alone(check: AloneCheck) bool {
        return check.alone_fn(check.context);
    }
};

pub const WorkflowStartMeta = struct {
    idempotency_key: []const u8 = "",
    source_revision: workflow_journal.SourceRevision = .latest,
    enqueued_commit: []const u8 = "",
};

pub const WorkflowStartResult = union(enum) {
    started: u32,
    existing: []const u8,
};

pub const Options = struct {
    config: actor_module.Config = .{},
    runners: Runners,
    preparer: Preparer,
    ring: ?Ring = null,
    /// Told after a row write of a run, also a failed one, that changes what the update shows
    /// (`actor.Shown`): the run changed in memory. A write that changes nothing it shows (the
    /// parent heard of the end) sends no second update.
    updated: ?UpdateSink = null,
    /// The limit plugins. Null: there is none, and nothing stops for usage.
    limit: ?limit_module.Hook = null,
    /// The host holds this reservation until the last cleanup job returns.
    cleaner: ?*cleanup_module.Cleaner = null,
    /// The project root folder; empty when unknown.
    project_root: []const u8 = "",
    /// The user's home folder for Tier-2 `~/.ymir/workflows/` and specialization resolution.
    home: []const u8 = "",
    /// The folder of planner.db, for the plan progress of an end notice; empty: none.
    state_root: []const u8 = "",
    /// The process probe of the long running checks. Null: no check runs and no long running
    /// notice goes.
    probe: ?Probe = null,
    /// Optional automatic failover on `.login` / `.quota` via `CredentialPool`.
    /// Null: no automatic failover; failed turns go directly to the actor.
    failover: ?Failover = null,
    /// Optional I/O backend for git checks (cancel guard); null uses global single-threaded I/O.
    io: ?std.Io = null,
    /// Prices tokens on every usage event without a precomputed estimate.
    pricer: prices.Pricer = .none,
    /// Optional git revision resolver for workflows; null uses `git rev-parse HEAD`.
    revision_resolver: ?RevisionResolver = null,
    /// Optional host callbacks for workflow runtime verbs (`check`, `inspect_tree`, remote target).
    workflow_hooks: ?WorkflowHooks = null,
    /// Optional multi-host liveness check; null assumes this scheduler is alone.
    alone: ?AloneCheck = null,
};

/// Target passed to workflow `check` and `inspect_tree` host hooks.
pub const CheckTarget = struct {
    child_id: []const u8 = "",
    branch: []const u8 = "",
    head: []const u8 = "",
};

/// Result of a workflow `inspect_tree` host hook.
pub const TreeState = struct {
    branch: []const u8 = "detached",
    dirty: bool = false,
};

/// Result of a workflow `check` host hook.
pub const CheckResult = union(enum) {
    passed,
    failed: struct {
        exit_code: i32 = 1,
        output: []const u8 = "",
    },
    missing_config,
};

/// Optional host callbacks injected into durable workflow execution (`check`, `inspect_tree`,
/// and non-local `target` remote dispatch).
pub const WorkflowHooks = struct {
    ctx: *anyopaque,
    inspect_tree: ?*const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        target: CheckTarget,
    ) workflow_runtime.CallbackError!TreeState = null,
    run_check: ?*const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        target: CheckTarget,
    ) workflow_runtime.CallbackError!CheckResult = null,
    dispatch_remote: ?*const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        target: []const u8,
        spec: workflow_runtime.RemoteSpec,
    ) workflow_runtime.CallbackError!workflow_runtime.StartResult = null,
    is_remote_active: ?*const fn (ctx: *anyopaque, run_id: []const u8) bool = null,
};

pub const CancelMode = enum { guarded, forced, internal };

pub const CancelGuard = struct {
    refusal: []const u8 = "",
    reason: []const u8 = "",
    tip: []const u8 = "",
};

/// A running run's row is written at most this often (ms) while its state stays running:
/// its usage waits, a change of state does not.
pub const SAVE_EVERY_MS: i64 = 2_000;
/// How long (ms) the periodic row writes wait for the lock of project.db. The host loop runs
/// them and serves each client, and the next tick writes the rows again.
const TICK_BUSY_MS: u31 = 50;

/// The most bytes the usage arena keeps between two usage events.
const USAGE_ARENA_KEPT_BYTES_MAX = 1 << 20;
/// The bytes of an answer that a run keeps in memory while its write fails: a longer answer
/// keeps its first bytes. The same limit as a report the search index takes.
const ANSWER_KEPT_BYTES_MAX = sources.REPORT_BYTES_MAX;

/// The head of the mail that tells a parent a limit decision or a failed limit call.
pub const LIMIT_PREFIX = coord_prompts.LIMIT_PREFIX;

/// What a parent reads when review run `{s}` ended without its verdict: its report is not
/// an approval.
pub const NO_VERDICT_TEXT = coord_prompts.NO_VERDICT_TEXT;

/// Records `merge_pending` in the branch ledger when an ended run is ahead of its base.
fn record_branch_end(scheduler: *Scheduler, index: u32) error{Busy}!void {
    const run = scheduler.actor.get(index);
    if (run.report_git.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const facts = std.json.parseFromSliceLeaky(
        git_facts.GitFacts,
        arena_state.allocator(),
        run.report_git,
        .{ .ignore_unknown_fields = true },
    ) catch return;
    const ahead = facts.ahead orelse return;
    if (ahead == 0) return;
    const branch_name = if (facts.branch.len != 0) facts.branch else run.wt_branch;
    const tip = if (facts.head.len != 0) facts.head else run.wt_tip;
    if (branch_name.len == 0) return;
    const now = if (run.ended_ms != 0) run.ended_ms else scheduler.clock.wall_ms();
    branch_ledger.record_run_end(scheduler.db, run.id, branch_name, tip, ahead, now) catch |err| {
        if (err == error.Busy) return error.Busy;
        std.log.warn("subagents: branch ledger record for {s} failed: {t}", .{ run.id, err });
    };
}

/// Files a branch verdict when a review run (`kind == .review` with `of=ID`) ends via
/// `done{status="pass"|"issues", summary=S}` without calling `review{}`.
fn record_review_verdict(scheduler: *Scheduler, index: u32) error{Busy}!void {
    const run = scheduler.actor.get(index);
    if (run.of.len == 0) return;
    if (run.kind != .review) return;
    if (run.state != .done) return;
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const details = try review_done_details(scheduler.db, arena, run);
    const verdict: branch_ledger.Verdict = details.verdict orelse switch (run.report) {
        .pass => .approve,
        .issues => .changes,
        .none, .blocked => return,
    };
    const existing = (branch_ledger.get(scheduler.db, arena, run.of) catch |err| {
        if (err == error.Busy) return error.Busy;
        std.log.warn("subagents: branch row for {s} was not read: {t}", .{ run.of, err });
        return;
    }) orelse return;
    if (existing.verdict != null and std.mem.eql(u8, existing.verdict_run, run.id)) return;
    const prev_verdict = branch_ledger.latest_verdict_by(
        scheduler.db,
        run.of,
        run.id,
    ) catch |err| blk: {
        if (err == error.Busy) return error.Busy;
        break :blk null;
    };
    if (prev_verdict != null) return;
    const now = if (run.ended_ms != 0) run.ended_ms else scheduler.clock.wall_ms();
    _ = branch_ledger.set_verdict_at(
        scheduler.db,
        run.of,
        verdict,
        run.id,
        details.summary,
        now,
    ) catch |err| {
        if (err == error.Busy) return error.Busy;
        std.log.warn("subagents: branch verdict for {s} by {s} failed: {t}", .{
            run.of, run.id, err,
        });
    };
}

const ReviewDoneDetails = struct {
    summary: []const u8,
    verdict: ?branch_ledger.Verdict = null,
};

fn review_done_details(
    db: db_module.Db,
    arena: std.mem.Allocator,
    run: *const Run,
) error{Busy}!ReviewDoneDetails {
    const raw_opt = db_module.result_get(db, arena, run) catch |err| {
        if (err == error.Busy) return error.Busy;
        std.log.warn("subagents: result of {s} was not read: {t}", .{ run.id, err });
        return .{ .summary = run.result };
    };
    if (raw_opt) |raw| {
        const Inner = struct { verdict: []const u8 = "" };
        const Fields = struct {
            summary: []const u8 = "",
            verdict: []const u8 = "",
            result: ?Inner = null,
        };
        if (std.json.parseFromSliceLeaky(Fields, arena, raw, .{
            .ignore_unknown_fields = true,
        })) |parsed| {
            const summary = if (std.mem.trim(u8, parsed.summary, " \t\r\n").len > 0)
                parsed.summary
            else
                run.result;
            const nested = if (parsed.result) |res|
                std.meta.stringToEnum(branch_ledger.Verdict, res.verdict)
            else
                null;
            const verdict = nested orelse
                std.meta.stringToEnum(branch_ledger.Verdict, parsed.verdict);
            return .{ .summary = summary, .verdict = verdict };
        } else |_| {}
    }
    return .{ .summary = run.result };
}

fn child_end_event(arena: std.mem.Allocator, run: *const Run) db_module.ChildEnd {
    const status: db_module.EndStatus = switch (run.state) {
        .done => switch (run.report) {
            .pass => .pass,
            .none, .issues => .issues,
            .blocked => .blocked,
        },
        .cancelled => .cancelled,
        .queued, .running, .sleeping, .failed, .died => .failed,
    };
    var head: []const u8 = "";
    if (run.report_git.len > 0) {
        const facts = std.json.parseFromSliceLeaky(
            git_facts.GitFacts,
            arena,
            run.report_git,
            .{ .ignore_unknown_fields = true },
        ) catch null;
        if (facts) |value| head = value.head;
    }
    return .{
        .run = run.id,
        .status = status,
        .exit = switch (run.state) {
            .done => 0,
            .died => run.death_code orelse 1,
            else => 1,
        },
        .tip = if (head.len != 0) head else if (run.wt_tip.len != 0) run.wt_tip else null,
    };
}

/// The end notice the parent reads (04 §2.4). Keep the display text byte for byte.
/// `answer` is the run's full last answer.
/// `subtree`: the totals of the run and every run under it; the token count and the
/// subtree cost come from them, the own cost from the run. `unjudged`: a review run ended
/// without its verdict.
pub fn end_text(
    gpa: std.mem.Allocator,
    run: *const Run,
    subtree: run_module.Usage,
    answer: []const u8,
    unjudged: bool,
    config: actor_module.Config,
) error{OutOfMemory}![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const event = child_end_event(arena.allocator(), run);
    return end_text_event(gpa, run, event, subtree, answer, unjudged, config);
}

fn end_text_event(
    gpa: std.mem.Allocator,
    run: *const Run,
    event: db_module.ChildEnd,
    subtree: run_module.Usage,
    answer: []const u8,
    unjudged: bool,
    config: actor_module.Config,
) error{OutOfMemory}![]u8 {
    var evidence_arena: std.heap.ArenaAllocator = .init(gpa);
    defer evidence_arena.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const evidence = if (run.report_red_green.len > 0)
        std.json.parseFromSliceLeaky(
            red_green.Report,
            evidence_arena.allocator(),
            run.report_red_green,
            .{ .ignore_unknown_fields = true },
        ) catch null
    else
        null;
    end_text_write(
        &out.writer,
        run,
        event,
        subtree,
        answer,
        evidence,
        unjudged,
        config,
    ) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn cause_next(cause: run_module.EndCause) coord_prompts.CauseNext {
    return switch (cause) {
        inline else => |tag| coord_prompts.CAUSE_NEXT.get(
            @field(coord_prompts.EndCause, @tagName(tag)),
        ),
    };
}

fn end_text_write(
    w: *std.Io.Writer,
    run: *const Run,
    event: db_module.ChildEnd,
    subtree: run_module.Usage,
    answer: []const u8,
    evidence: ?red_green.Report,
    unjudged: bool,
    config: actor_module.Config,
) std.Io.Writer.Error!void {
    const head = switch (event.status) {
        .pass, .issues, .blocked => "completed",
        .cancelled => "cancelled",
        .failed => "FAILED",
    };
    // The notice has always shown 0/1. The event keeps the actual process code if known.
    const code: i64 = if (event.status == .failed) 1 else event.exit;
    try w.print(
        "[ymir_subagent {s}] **{t}** (runId `{s}`, exit {d})",
        .{ head, run.role, event.run, code },
    );
    if (run.name.len != 0) try w.print(" {s}", .{run.name});
    if (run.state != .done and
        run.@"error".len != 0) try w.print(" ({t}: {s})", .{ run.state, run.@"error" });
    if (run.attempts > 1) try w.print(" · attempt {d}", .{run.attempts});
    if (run.state != .done and run.cause != .none and run.cause != .cancelled) {
        try w.print(" · cause {t}", .{run.cause});
        const n = run.retries.counts[@backingInt(run.cause)];
        if (n > 0) try w.print(", {d} automatic retr{s} spent", .{ n, if (n == 1) "y" else "ies" });
    }
    if (unjudged) try w.print("\n" ++ NO_VERDICT_TEXT, .{run.id});
    if (run.state == .died) switch (run.restart) {
        .temporary => try w.writeAll(coord_prompts.END_TEMPORARY_NOT_RESTARTED),
        .transient => try w.print(
            coord_prompts.END_CRASHED_AGAIN_FMT,
            .{ run.restarts, config.restart_max, @divTrunc(config.restart_window_ms, 60_000) },
        ),
    };
    if (run.group.len != 0) try w.print("\n\nGroup \"{s}\" ({t}).", .{ run.group, run.strategy });
    // A turn here is one model call: a turn with a tool call and its answer counts 2.
    try w.print(
        "\nUsage: {d} turns, {d} tokens, {d} s active; answer cost own: ",
        .{ run.calls, subtree.input + subtree.output, @divTrunc(run.active_ms, 1000) },
    );
    const reported = if (run.cost_reported > 0) run.cost_reported else run.cost;
    try cost_text(w, reported, run.cost_estimate);
    try w.writeAll("; subtree: ");
    try cost_text(w, subtree.cost, subtree.cost_estimate);
    try w.writeAll(" (excludes summaries and keepwarm)");
    // The lines before the answer: unless the run simply ended well, its status and what the
    // parent can do; then report{}'s result.
    const status = Status.status_of(run, .{});
    var lines = false;
    if (status.phase != .done) {
        try w.writeAll("\n\nStatus: ");
        try Status.write_text(w, run, status);
        if (status.phase == .failed) {
            switch (cause_next(run.cause)) {
                .none => {},
                .text => |next| try w.print("\nNext: {s}", .{next}),
                .@"resume" => |lead| try w.print(
                    coord_prompts.END_NEXT_RESUME_FMT,
                    .{ lead, run.id },
                ),
            }
        } else {
            const next = Status.next(status.reason);
            if (next.len != 0) try w.print("\nNext: {s}", .{next});
        }
        lines = true;
    }
    if (evidence) |report| {
        try w.writeAll(if (lines) "\n" else "\n\n");
        try red_green.write_notice(w, report);
        lines = true;
    }
    if (lines or answer.len != 0) try w.print("\n\n{s}", .{answer});
}

/// Estimates `call.cost_estimate` from `options.pricer` when absent and tokens were used.
/// Leaves `cost_estimate` null when the model is unpriced or has no rate for a used class.
fn price_usage(scheduler: *Scheduler, index: u32, call: *run_module.Usage) void {
    if (call.cost_estimate != null) return;
    if (call.input <= 0 and call.output <= 0 and call.cache_read <= 0 and call.cache_write <= 0) {
        return;
    }
    const parts = run_module.split_model(scheduler.actor.get(index).model);
    if (parts.provider.len == 0 or parts.model.len == 0) return;
    call.cost_estimate = scheduler.options.pricer.cost(parts.provider, parts.model, .{
        .input = @intCast(@max(0, call.input)),
        .output = @intCast(@max(0, call.output)),
        .cache_read = @intCast(@max(0, call.cache_read)),
        .cache_write = @intCast(@max(0, call.cache_write)),
    });
}

/// The parent must act on this end: the run did not end well, ended without its report, or is
/// blocked.
fn end_urgent(run: *const Run) bool {
    const status = Status.status_of(run, .{});
    return run.state != .done or status.reason == .no_report or status.phase == .blocked;
}

pub fn cost_text(
    w: *std.Io.Writer,
    reported: f64,
    estimate: ?f64,
) std.Io.Writer.Error!void {
    if (reported > 0) {
        if (reported < 0.005) return w.writeAll("reported <$0.01");
        return w.print("reported ${d:.2}", .{reported});
    }
    if (estimate) |est| {
        if (est > 0) {
            if (est < 0.005) return w.writeAll("estimated <$0.01");
            return w.print("estimated ${d:.2}", .{est});
        }
    }
    return w.writeAll("cost unknown");
}

/// The parent's notice of a nudge (04 §2.4): the end notice's header form, the status, what
/// the parent can do, and the run's last text.
pub fn nudge_text(
    gpa: std.mem.Allocator,
    run: *const Run,
    last: []const u8,
) error{OutOfMemory}![]u8 {
    const name_space: []const u8 = if (run.name.len != 0) " " else "";
    return gpa.print(coord_prompts.NUDGE_TEXT_FMT, .{
        run.role,
        run.id,
        name_space,
        run.name,
        last,
    });
}

/// The mail a `monitor` link sends when the watched run ends.
pub fn down_text(gpa: std.mem.Allocator, run: *const Run) error{OutOfMemory}![]u8 {
    if (run.@"error".len == 0) return gpa.print(
        coord_prompts.DOWN_TEXT_FMT,
        .{ run.id, run.role, run.state },
    );
    return gpa.print(
        coord_prompts.DOWN_TEXT_ERROR_FMT,
        .{ run.id, run.role, run.state, run.@"error" },
    );
}

/// The error of a running row that no entry held when the scheduler adopted it: no process
/// of this host runs it, so its agent is gone.
pub const LOST = coord_prompts.LOST;

/// How often the live rows are compared with the run table in memory: the tree check interval.
pub const ADOPT_CHECK_MS: i64 = cleanup_module.CHECK_MS;

/// The wire form of a run's usage; a cost of 0 is unknown.
/// The length of the first `ANSWER_KEPT_BYTES_MAX` bytes of `answer`, cut back to the start
/// of a UTF-8 character.
fn answer_kept_len(answer: []const u8) usize {
    if (answer.len <= ANSWER_KEPT_BYTES_MAX) return answer.len;
    comptime assert(ANSWER_KEPT_BYTES_MAX >= 3);
    var len: usize = ANSWER_KEPT_BYTES_MAX;
    // A UTF-8 character has at most 3 continuation bytes.
    for (0..3) |_| {
        if ((answer[len] & 0xC0) != 0x80) break;
        len -= 1;
    }
    assert(len <= ANSWER_KEPT_BYTES_MAX);
    return len;
}

fn count_of(counts: run_module.Usage) protocol.UsageCount {
    return .{
        .input = counts.input,
        .output = counts.output,
        .cache_read = counts.cache_read,
        .cache_write = counts.cache_write,
        .cost = if (counts.cost > 0) counts.cost else null,
        .calls = counts.calls,
    };
}

pub fn init(gpa: std.mem.Allocator, db: Db, clock: clock_module.Clock, options: Options) Scheduler {
    return .{
        .gpa = gpa,
        .actor = .init(gpa, options.config),
        .db = db,
        .clock = clock,
        .options = options,
        .usage_arena = .init(gpa),
        .trees_arena = .init(gpa),
    };
}

/// A row or answer that still waits for its write gets one last try; one that fails again
/// is lost, with a log line. project.db must still be open.
pub fn deinit(scheduler: *Scheduler) void {
    scheduler.shutting_down = true;
    const busy = scheduler.save_unsaved(.all);
    if (!busy) scheduler.flush_pending_ends(.all);
    for (scheduler.pending_ends.items) |item| {
        const run = scheduler.actor.get(item.run);
        std.log.warn(
            "subagents: end of run {s} did not reach project.db before the close ({t} lost)",
            .{ run.id, item.stage },
        );
    }
    scheduler.pending_ends.deinit(scheduler.gpa);
    for (scheduler.actor.entries.items) |entry| {
        if (!entry.unsaved and entry.answer_unsaved == null) continue;
        const what = if (entry.answer_unsaved != null)
            "its last change and its answer are"
        else
            "its last change is";
        std.log.warn(
            "subagents: run {s} did not reach project.db before the close: {s} lost",
            .{ entry.run.id, what },
        );
    }
    for (scheduler.inline_stages.items) |*item| item.deinit(scheduler.gpa);
    scheduler.inline_stages.deinit(scheduler.gpa);
    for (scheduler.inline_solo_actors.items) |*item| item.deinit(scheduler.gpa);
    scheduler.inline_solo_actors.deinit(scheduler.gpa);
    for (scheduler.resumes_held.items) |held| scheduler.gpa.free(held.text);
    scheduler.resumes_held.deinit(scheduler.gpa);
    scheduler.usage_arena.deinit();
    scheduler.trees_arena.deinit();
    if (scheduler.slot_lookup_db) |*pool_db| pool_db.close();
    scheduler.actor.deinit();
    scheduler.* = undefined;
}

pub const Error = actor_module.Error || db_module.Error || error{ LimitRefused, CleanupBusy };

pub const CLEANUP_BUSY = coord_prompts.CLEANUP_BUSY;

const HeldResume = struct { run: u32, text: []u8 };

/// Keeps the resume of run `index` until the cleanup check that holds the run ends. A
/// second resume of the same run in that time is refused.
fn resume_hold(scheduler: *Scheduler, index: u32, text: []const u8) Error!void {
    for (scheduler.resumes_held.items) |held| {
        if (held.run == index) return error.CleanupBusy;
    }
    assert(scheduler.resumes_held.items.len < actor_module.RUNS_MAX);
    const owned = try scheduler.gpa.dupe(u8, text);
    errdefer scheduler.gpa.free(owned);
    try scheduler.resumes_held.append(scheduler.gpa, .{ .run = index, .text = owned });
}

/// Whether a resume of run `index` waits for the cleanup check of the run.
pub fn resume_waits(scheduler: *const Scheduler, index: u32) bool {
    for (scheduler.resumes_held.items) |held| {
        if (held.run == index) return true;
    }
    return false;
}

/// The cleanup check of run `index` ended: a resume that waited for it goes now.
pub fn resume_release(scheduler: *Scheduler, index: u32) void {
    const position = for (scheduler.resumes_held.items, 0..) |held, i| {
        if (held.run == index) break i;
    } else return;
    const held = scheduler.resumes_held.swapRemove(position);
    defer scheduler.gpa.free(held.text);
    scheduler.send(.{ .@"resume" = .{ .run = index, .text = held.text } }) catch |err|
        std.log.warn("subagents: the held resume of run {d} did not go: {t}", .{ index, err });
}

/// The reasons of the last start that a limit refused.
pub fn refused(scheduler: *const Scheduler) []const u8 {
    assert(scheduler.refused_len <= scheduler.refused_buffer.len);
    return scheduler.refused_buffer[0..scheduler.refused_len];
}

/// Takes one message and runs its effects; effects may feed more messages (a told
/// notice), which run before this returns. A tick first writes again the rows that did
/// not reach project.db, and adopts the lost live rows when the check is due.
pub fn send(scheduler: *Scheduler, msg: Msg) Error!void {
    const changes_cleanup: ?u32 = switch (msg) {
        .@"resume" => |value| value.run,
        .cleanup_decide => |decision| decision.run,
        else => null,
    };
    if (changes_cleanup) |index| {
        if (scheduler.options.cleaner) |cleaner| {
            if (msg == .@"resume") {
                cleaner.suppress_trim(index, scheduler.actor.get(index).wt_path);
            }
            if (cleaner.reserves(index)) {
                // A resume waits for the check; a cleanup decision cannot. A trim decides
                // nothing: a decision goes on, and its next check waits for the trim.
                if (msg == .@"resume") {
                    return scheduler.resume_hold(msg.@"resume".run, msg.@"resume".text);
                }
                if (cleaner.decides(index)) return error.CleanupBusy;
            }
        }
    }
    if (msg == .tick or !scheduler.limits_loaded) scheduler.limits_step();
    if (msg == .tick) {
        const busy = scheduler.save_unsaved(.due);
        if (!busy) scheduler.flush_pending_ends(.due);
        scheduler.tick_flushed_pending = true;
        scheduler.adopt_due();
        scheduler.check_typed_waits();
        try scheduler.long_samples();
    }
    defer if (msg == .tick) {
        scheduler.tick_flushed_pending = false;
    };
    // The full last answer goes on the row before the end notice reads it.
    // A failed write keeps the answer for a later tick (`answer_put`): the run still takes
    // the message.
    if (msg == .turn_ended and msg.turn_ended.end == .done) scheduler.turn_answer_put(
        msg.turn_ended.run,
        msg.turn_ended.end.done,
        nudged_turn(scheduler.actor.get(msg.turn_ended.run)),
    );
    var effects: Effects = .{};
    const now_ms = scheduler.clock.wall_ms();
    var effective_msg = msg;
    var exhausted_msg: ?[]u8 = null;
    defer if (exhausted_msg) |buf| scheduler.gpa.free(buf);
    if (msg == .turn_ended and msg.turn_ended.end == .failed) {
        const f = msg.turn_ended.end.failed;
        switch (try scheduler.try_failover(
            msg.turn_ended.run,
            f.cause,
            f.@"error",
            now_ms,
        )) {
            .none => {},
            .rotated => return,
            .all_exhausted => |text| {
                exhausted_msg = text;
                scheduler.actor.get(msg.turn_ended.run).restart = .temporary;
                effective_msg = .{ .turn_ended = .{
                    .run = msg.turn_ended.run,
                    .end = .{ .failed = .{ .cause = f.cause, .@"error" = text } },
                } };
            },
        }
    }
    switch (effective_msg) {
        .usage => |*u| scheduler.price_usage(u.run, &u.call),
        .turn_ended => |*t| if (t.usage.calls > 0) scheduler.price_usage(t.run, &t.usage),
        else => {},
    }
    try scheduler.actor.receive(effective_msg, now_ms, &effects);
    // A tick counted the active time itself.
    if (msg != .tick) scheduler.actor.count_active(now_ms);
    if (msg == .@"resume") {
        const resumed = msg.@"resume".run;
        if (!scheduler.actor.get(resumed).state.terminal()) {
            if (scheduler.find_pending_end(resumed)) |pending_idx| {
                _ = scheduler.pending_ends.orderedRemove(pending_idx);
                scheduler.release_claims(resumed) catch |err| {
                    std.log.warn(
                        "subagents: releasing prior claims before resume of {s} failed: {t}",
                        .{ scheduler.actor.get(resumed).id, err },
                    );
                };
            }
        }
    }
    // A report is written at once; it does not wait for the save interval.
    const save_now: ?u32 = if (msg == .report) msg.report.run else null;
    try scheduler.run_effects(&effects, save_now);
}

/// Runs the effects in order. A row write that fails does not stop the rest: `persist`
/// marked the run unsaved, and a later tick writes it again. Any other failure stops here.
/// The row of `save_now` is written at once, also inside its save interval.
fn run_effects(scheduler: *Scheduler, effects: *const Effects, save_now: ?u32) Error!void {
    for (effects.slice()) |effect| {
        scheduler.run_effect(effect, save_now) catch |err| {
            if (effect == .persist) continue;
            return err;
        };
    }
}

/// Samples the process tree of each long running call whose check is due, and gives the
/// actor the sample: the check runs there, with no model.
fn long_samples(scheduler: *Scheduler) Error!void {
    const probe = scheduler.options.probe orelse return;
    const now_ms = scheduler.clock.wall_ms();
    const count: u32 = @intCast(scheduler.actor.entries.items.len);
    assert(count <= actor_module.RUNS_MAX);
    for (0..count) |i| {
        const index: u32 = @intCast(i);
        if (!scheduler.actor.long_due(index, now_ms)) continue;
        const cpu = probe.cpu(scheduler.actor.get(index));
        try scheduler.send(.{ .long_sample = .{ .run = index, .cpu = cpu } });
    }
}

/// The rows that `save_unsaved` writes: those whose save interval passed, or all of them.
const SaveScope = enum { due, all };

/// Causal stage of an ended run's durable writes to project.db:
/// run row -> end event -> branch ledger -> review verdict -> parent/monitor mail -> claim release.
const EndStage = enum {
    run_row,
    event,
    branch_end,
    review_verdict,
    mail,
    claims,
};

/// Durable retry state for one ended run whose project.db writes hit SQLITE_BUSY under
/// `TICK_BUSY_MS`. Retried in FIFO order on subsequent ticks and flushed on `deinit`.
const PendingEnd = struct {
    run: u32,
    ended_ms: i64,
    at_ms: i64,
    stage: EndStage,
    warned: bool = false,
};

const PENDING_ENDS_MAX: usize = actor_module.RUNS_MAX;

const PendingOutcome = enum { done, busy, failed };

/// Writes again each run whose last row write or answer write failed, and each running run
/// whose change waits for its save interval (`scope`). A write that fails again keeps the
/// mark and the answer (and logs nothing more): the next tick tries again. A tick stops at a
/// held lock: each later row would wait for the same lock while no client gets a reply.
/// Returns `true` when saving stopped early on the first `error.Busy` (`.due` or `.all`).
fn save_unsaved(scheduler: *Scheduler, scope: SaveScope) bool {
    // `.all` uses the full `busy_ms` timeout instead of `TICK_BUSY_MS`, still stopping on busy.
    if (scope == .due) scheduler.tick_busy_enter();
    defer if (scope == .due) scheduler.tick_busy_leave();
    const now_ms = scheduler.clock.wall_ms();
    for (0..scheduler.actor.entries.items.len) |i| {
        const entry = &scheduler.actor.entries.items[i];
        const waits = entry.dirty and switch (scope) {
            .due => !save_waits(entry, now_ms),
            .all => true,
        };
        if (!entry.unsaved and entry.answer_unsaved == null and !waits) continue;
        scheduler.persist(@intCast(i)) catch |err| switch (err) {
            error.Busy => return true,
            else => {},
        };
    }
    return false;
}

fn tick_busy_enter(scheduler: *Scheduler) void {
    if (scheduler.tick_busy_depth == 0) scheduler.busy_wait_set(TICK_BUSY_MS);
    scheduler.tick_busy_depth += 1;
}

fn tick_busy_leave(scheduler: *Scheduler) void {
    assert(scheduler.tick_busy_depth > 0);
    scheduler.tick_busy_depth -= 1;
    if (scheduler.tick_busy_depth == 0) scheduler.busy_wait_set(scheduler.busy_ms);
}

fn busy_wait_set(scheduler: *Scheduler, timeout_ms: u31) void {
    scheduler.db.busy_timeout(timeout_ms) catch |err|
        std.log.warn("subagents: the busy timeout of project.db was not set: {t}", .{err});
}

fn find_pending_end(scheduler: *const Scheduler, index: u32) ?usize {
    for (scheduler.pending_ends.items, 0..) |item, i| {
        if (item.run == index) return i;
    }
    return null;
}

fn enqueue_pending_end(scheduler: *Scheduler, state: PendingEnd) void {
    var item = state;
    if (!item.warned) {
        item.warned = true;
        std.log.warn(
            "subagents: end write ({t}) of {s} hit project.db lock; retrying on later tick",
            .{ item.stage, scheduler.actor.get(item.run).id },
        );
    }
    if (scheduler.find_pending_end(item.run)) |existing| {
        scheduler.pending_ends.items[existing] = item;
        return;
    }
    if (scheduler.pending_ends.items.len >= PENDING_ENDS_MAX) {
        std.log.warn(
            "subagents: pending end queue full ({d}); dropping {t} of {s}",
            .{ PENDING_ENDS_MAX, item.stage, scheduler.actor.get(item.run).id },
        );
        return;
    }
    scheduler.pending_ends.append(scheduler.gpa, item) catch |err| {
        std.log.warn(
            "subagents: pending end write ({t}) of {s} could not be queued: {t}",
            .{ item.stage, scheduler.actor.get(item.run).id, err },
        );
    };
}

/// Runs the remaining causal stages of an ended run:
/// `run_row -> event -> branch_end -> review_verdict -> mail -> claims`.
/// Updates `state.stage` in place as each stage commits so a retry after `error.Busy` never
/// repeats an already-committed write.
fn run_end_steps(scheduler: *Scheduler, state: *PendingEnd) PendingOutcome {
    const index = state.run;
    const entry = &scheduler.actor.entries.items[index];
    if (entry.gone) return .done;
    const run = &entry.run;
    if (!run.state.terminal() or run.ended_ms != state.ended_ms) {
        return .done;
    }

    if (state.stage == .run_row) {
        if (entry.unsaved or entry.answer_unsaved != null) {
            scheduler.persist(index) catch |err| switch (err) {
                error.Busy => return .busy,
                else => {},
            };
        }
        state.stage = .event;
    }

    if (state.stage == .event) {
        scheduler.end_event_at(index, state.at_ms) catch |err| switch (err) {
            error.Busy => return .busy,
            else => std.log.warn(
                "subagents: the end event of {s} was not written: {t}",
                .{ run.id, err },
            ),
        };
        state.stage = .branch_end;
    }

    if (state.stage == .branch_end) {
        scheduler.record_branch_end(index) catch |err| switch (err) {
            error.Busy => return .busy,
        };
        state.stage = .review_verdict;
    }

    if (state.stage == .review_verdict) {
        scheduler.record_review_verdict(index) catch |err| switch (err) {
            error.Busy => return .busy,
        };
        scheduler.close_ended_plan_steps(index);
        state.stage = .mail;
    }

    if (state.stage == .mail) {
        if (!scheduler.actor.get(index).told) {
            scheduler.tell(index) catch |err| switch (err) {
                error.Busy => return .busy,
                else => {
                    std.log.warn(
                        "subagents: the end notice of {s} failed: {t}",
                        .{ scheduler.actor.get(index).id, err },
                    );
                    scheduler.actor.entries.items[index].end_notice_pending = false;
                },
            };
        }
        state.stage = .claims;
    }

    if (state.stage == .claims) {
        scheduler.release_claims(index) catch |err| switch (err) {
            error.Busy => return .busy,
            else => {
                std.log.warn(
                    "subagents: releasing claims of {s} failed: {t}",
                    .{ scheduler.actor.get(index).id, err },
                );
                return .failed;
            },
        };
    }

    return .done;
}

/// Handles an `.end_notice` effect under `TICK_BUSY_MS`. If the preceding `.persist` failed
/// with `error.Busy` (`row_busy`), defers from `.run_row` without stalling further; otherwise
/// starts at `.run_row` when the row or answer is still unsaved, or `.event` when committed,
/// and enqueues the remaining stage on `error.Busy`.
fn handle_end_notice(scheduler: *Scheduler, index: u32, row_busy: bool) void {
    const entry = &scheduler.actor.entries.items[index];
    const ended_ms = entry.run.ended_ms;
    if (scheduler.find_pending_end(index)) |existing_idx| {
        if (scheduler.pending_ends.items[existing_idx].ended_ms == ended_ms) {
            if (scheduler.tick_flushed_pending) return;
            var state = scheduler.pending_ends.items[existing_idx];
            scheduler.tick_busy_enter();
            defer scheduler.tick_busy_leave();
            switch (scheduler.run_end_steps(&state)) {
                .done, .failed => {
                    if (scheduler.find_pending_end(index)) |cur| {
                        _ = scheduler.pending_ends.orderedRemove(cur);
                    }
                },
                .busy => {
                    if (scheduler.find_pending_end(index)) |cur| {
                        scheduler.pending_ends.items[cur] = state;
                    }
                },
            }
            return;
        }
        _ = scheduler.pending_ends.orderedRemove(existing_idx);
    }

    const needs_row = row_busy or entry.unsaved or entry.answer_unsaved != null;
    var state: PendingEnd = .{
        .run = index,
        .ended_ms = ended_ms,
        .at_ms = scheduler.clock.wall_ms(),
        .stage = if (needs_row) .run_row else .event,
    };
    if (row_busy) {
        scheduler.enqueue_pending_end(state);
        return;
    }

    scheduler.tick_busy_enter();
    defer scheduler.tick_busy_leave();
    switch (scheduler.run_end_steps(&state)) {
        .done, .failed => {},
        .busy => scheduler.enqueue_pending_end(state),
    }
}

/// Flushes deferred run-end writes in FIFO order. Under `.due` (tick), uses `TICK_BUSY_MS`;
/// under `.all` (shutdown/drain), uses `busy_ms`. Both stop at the first `error.Busy` so a
/// held lock never multiplies waits across queued entries.
fn flush_pending_ends(scheduler: *Scheduler, scope: SaveScope) void {
    if (scheduler.pending_ends.items.len == 0) return;
    if (scope == .due) scheduler.tick_busy_enter();
    defer if (scope == .due) scheduler.tick_busy_leave();
    var idx: usize = 0;
    while (idx < scheduler.pending_ends.items.len) {
        const target_run = scheduler.pending_ends.items[idx].run;
        var state = scheduler.pending_ends.items[idx];
        switch (scheduler.run_end_steps(&state)) {
            .done, .failed => {
                if (scheduler.find_pending_end(target_run)) |cur| {
                    _ = scheduler.pending_ends.orderedRemove(cur);
                    if (cur < idx) idx -= 1;
                }
            },
            .busy => {
                if (scheduler.find_pending_end(target_run)) |cur| {
                    scheduler.pending_ends.items[cur] = state;
                }
                return;
            },
        }
    }
}

/// Whether a row write of `entry` waits: the run was running at its last write and is
/// still running, and `SAVE_EVERY_MS` has not passed since. A change of state, a failed
/// write and a kept answer do not wait.
fn save_waits(entry: *const actor_module.Entry, now_ms: i64) bool {
    if (entry.unsaved or entry.answer_unsaved != null) return false;
    if (entry.run.state != .running) return false;
    const saved = entry.saved orelse return false;
    if (saved != .running) return false;
    return now_ms - entry.saved_ms < SAVE_EVERY_MS;
}

/// Takes a message whose loss leaves a run stuck: a turn end, a runner exit or the `told`
/// of an end notice. It has no error path. The actor's step comes first, so a failed row write
/// cannot keep the run
/// running; then the full answer goes on the row (`answer_put`: a failed write keeps it for
/// a later tick); then every effect runs, also after one
/// fails, so the end notice and the parent's wake still go. Each failure is logged. When
/// the actor's own step fails (out of memory), the effects it made so far still run.
pub fn send_end(scheduler: *Scheduler, msg: Msg) void {
    const index = switch (msg) {
        .turn_ended => |t| t.run,
        .exited => |e| e.run,
        .told => |t| t.run,
        // A programmer error: the other messages go through `send`.
        else => unreachable,
    };
    const nudged = nudged_turn(scheduler.actor.get(index));
    var effects: Effects = .{};
    const now_ms = scheduler.clock.wall_ms();
    var effective_msg = msg;
    var exhausted_msg: ?[]u8 = null;
    defer if (exhausted_msg) |buf| scheduler.gpa.free(buf);
    if (msg == .turn_ended and msg.turn_ended.end == .failed) {
        const f = msg.turn_ended.end.failed;
        const outcome: FailoverOutcome = scheduler.try_failover(
            index,
            f.cause,
            f.@"error",
            now_ms,
        ) catch |err| blk: {
            std.log.warn("subagents: failover check for run {d} failed: {t}", .{ index, err });
            break :blk .none;
        };
        switch (outcome) {
            .none => {},
            .rotated => return,
            .all_exhausted => |text| {
                exhausted_msg = text;
                scheduler.actor.get(index).restart = .temporary;
                effective_msg = .{ .turn_ended = .{
                    .run = index,
                    .end = .{ .failed = .{ .cause = f.cause, .@"error" = text } },
                } };
            },
        }
    }
    scheduler.actor.receive(effective_msg, now_ms, &effects) catch |err| {
        std.log.warn("subagents: the end of run {d} was not fully taken: {t}", .{ index, err });
    };
    scheduler.actor.count_active(now_ms);
    if (msg == .turn_ended and msg.turn_ended.end == .done) scheduler.turn_answer_put(
        index,
        msg.turn_ended.end.done,
        nudged,
    );
    for (effects.slice()) |effect| {
        scheduler.run_effect(effect, null) catch |err| {
            // A failed row write was logged once and marked unsaved by `persist`.
            if (effect == .persist) continue;
            std.log.warn("subagents: an effect of the end of run {d} failed: {t}", .{ index, err });
        };
    }
}

/// Writes the full last answer of `index`. When the write fails, or the row itself waits
/// for a write, the entry keeps the answer (its first `ANSWER_KEPT_BYTES_MAX` bytes), with
/// one log line until a write reaches project.db: `persist` writes it with the row, so the
/// row's `ended` and its answer arrive together. A newer answer replaces a kept one.
fn answer_put(scheduler: *Scheduler, index: u32, answer: []const u8) void {
    assert(index < scheduler.actor.entries.items.len);
    const gpa = scheduler.actor.gpa;
    const entry = &scheduler.actor.entries.items[index];
    const logged = entry.answer_unsaved != null or entry.unsaved;
    // A row that waits for its write may not exist yet: an update would write nothing.
    const written = if (entry.unsaved) false else written_blk: {
        scheduler.tick_busy_enter();
        defer scheduler.tick_busy_leave();
        break :written_blk if (db_module.run_answer_put(
            scheduler.db,
            entry.run.id,
            answer,
        )) |_| true else |err| written: {
            if (!logged) std.log.warn(
                "subagents: the answer of run {s} did not reach project.db: {t}; " ++
                    "it is written again on a later tick",
                .{ entry.run.id, err },
            );
            break :written false;
        };
    };
    // A kept older answer must not overwrite the newer one.
    if (entry.answer_unsaved) |old| gpa.free(old);
    entry.answer_unsaved = null;
    if (written) return;
    entry.answer_unsaved = gpa.dupe(u8, answer[0..answer_kept_len(answer)]) catch |err| {
        std.log.warn("subagents: the answer of run {s} is lost: {t}", .{ entry.run.id, err });
        return;
    };
}

/// Whether the running turn of `run` is the one the report nudge started.
fn nudged_turn(run: *const Run) bool {
    if (run.state != .running or (!run.nudged and !run.no_done_nudged)) return false;
    return std.mem.eql(u8, run.resume_text, actor_module.NUDGE_TEXT) or
        std.mem.startsWith(u8, run.resume_text, actor_module.NO_DONE_NUDGE_PREFIX);
}

/// Writes the answer of a turn of `index`. The turn that the report nudge started adds its
/// text to the answer of the turn before it: the parent reads both.
fn turn_answer_put(scheduler: *Scheduler, index: u32, text: []const u8, nudged: bool) void {
    if (!nudged) return scheduler.answer_put(index, text);
    const gpa = scheduler.gpa;
    const read = scheduler.answer_read(gpa, index) catch |err| read: {
        std.log.warn("subagents: the answer of run {d} was not read: {t}", .{ index, err });
        break :read null;
    };
    const before = read orelse return scheduler.answer_put(index, text);
    defer gpa.free(before);
    if (before.len == 0) return scheduler.answer_put(index, text);
    const joined = gpa.print("{s}\n\n{s}", .{ before, text }) catch
        return scheduler.answer_put(index, text);
    defer gpa.free(joined);
    scheduler.answer_put(index, joined);
}

/// The full last answer of `index` (owned by `gpa`): the kept one whose write failed, else
/// the row's; null when there is no row.
pub fn answer_read(scheduler: *Scheduler, gpa: std.mem.Allocator, index: u32) Error!?[]u8 {
    assert(index < scheduler.actor.entries.items.len);
    const entry = &scheduler.actor.entries.items[index];
    if (entry.answer_unsaved) |answer| {
        assert(answer.len <= ANSWER_KEPT_BYTES_MAX);
        return try gpa.dupe(u8, answer);
    }
    return db_module.run_answer(scheduler.db, gpa, entry.run.id);
}

/// Admits a start request: the run is written queued before the reply goes. The actor
/// owns `run` from here, on an error too. A run the actor took whose admission failed
/// ends failed with cause `start`: it never runs without its reply.
/// Each limit plugin first decides: `refuse` (or `stop`) frees the run and returns
/// `error.LimitRefused` (the reasons: `refused`); `hold` admits it queued, with no process,
/// asked again every `limit_recheck_ms` as a held run is.
fn map_journal_error(err: workflow_journal.Error) Error {
    return switch (err) {
        error.VersionNewer, error.VersionOlder, error.ObjectMismatch => error.BadRow,
        else => |e| e,
    };
}

pub fn resolve_workflow_revision(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    cwd: []const u8,
) error{OutOfMemory}![]const u8 {
    const dir = if (cwd.len > 0) cwd else scheduler.options.project_root;
    if (scheduler.options.revision_resolver) |resolver| {
        const resolved = try resolver.resolve_fn(resolver.context, arena, dir);
        return resolved orelse "";
    }
    if (dir.len == 0) return "";
    const io = scheduler.options.io orelse std.Io.Threaded.global_single_threaded.io();
    return workflow_runtime.resolve_git_head(arena, io, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => "",
    };
}

fn gate_start(scheduler: *Scheduler, gated: *Run) Error!void {
    // A reviewer is a read-only leaf: the run under review keeps its review at any level.
    const level = scheduler.actor.level_under(gated.parent);
    if (gated.role != .reviewer and level > actor_module.NEST_MAX) {
        const text = std.mem.print(
            &scheduler.refused_buffer,
            "subagents nest at most {d} levels: {s} is at level {d}",
            .{ actor_module.NEST_MAX, gated.parent, level - 1 },
        ) catch scheduler.refused_buffer[0..0];
        scheduler.refused_len = @intCast(text.len);
        return error.LimitRefused;
    }
    if (gated.workflow_id.len == 0 and gated.parent.len > 0) {
        if (scheduler.actor.find(gated.parent)) |parent_idx| {
            const parent = scheduler.actor.get(parent_idx);
            const inherited = if (parent.role == .workflow)
                parent.id
            else
                parent.workflow_id;
            if (inherited.len > 0) try gated.set(scheduler.gpa, "workflow_id", inherited);
        }
    }
    if (gated.role == .workflow and gated.workflow_name.len > 0 and
        !try scheduler.is_reusable_workflow_template(gated))
    {
        if (try scheduler.has_live_workflow_name(gated.workflow_name)) {
            const text = std.mem.print(
                &scheduler.refused_buffer,
                "workflow name \"{s}\" is already live",
                .{gated.workflow_name},
            ) catch scheduler.refused_buffer[0..0];
            scheduler.refused_len = @intCast(text.len);
            return error.LimitRefused;
        }
    }
    try scheduler.start_gate(gated);
}

fn admit_gated(scheduler: *Scheduler, gated: Run) Error!u32 {
    const index: u32 = @intCast(scheduler.actor.entries.items.len);
    scheduler.admit(gated) catch |err| {
        if (scheduler.actor.entries.items.len > index) {
            var buffer: [64]u8 = undefined;
            const text = std.mem.print(
                &buffer,
                "the start was not admitted: {t}",
                .{err},
            ) catch unreachable;
            scheduler.send(.{ .start_failed = .{
                .run = index,
                .@"error" = text,
            } }) catch |send_err|
                std.log.warn(
                    "subagents: the start failure of run {d} was not sent: {t}",
                    .{ index, send_err },
                );
        }
        return err;
    };
    assert(index < scheduler.actor.entries.items.len);
    const added = scheduler.actor.get(index);
    const at = scheduler.clock.wall_ms();
    db_module.event_add(scheduler.db, at, added.id, .start, added.task) catch |err|
        std.log.warn("subagents: the start event of {s} was not written: {t}", .{ added.id, err });
    return index;
}

pub fn start(scheduler: *Scheduler, run: Run) Error!u32 {
    var gated = run;
    scheduler.gate_start(&gated) catch |err| {
        gated.deinit(scheduler.gpa);
        return err;
    };
    return scheduler.admit_gated(gated);
}

/// Checks start gates, registers `workflow_run_meta` atomically (deduplicating on
/// `(parent, idempotency_key)`), and admits the workflow run only if it is newly created.
pub fn start_workflow(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    run: Run,
    meta: WorkflowStartMeta,
) Error!WorkflowStartResult {
    var gated = run;
    scheduler.gate_start(&gated) catch |err| {
        gated.deinit(scheduler.gpa);
        return err;
    };
    const reg = workflow_journal.register_run(scheduler.db, arena, .{
        .run = gated.id,
        .owner_session = gated.parent,
        .idempotency_key = meta.idempotency_key,
        .enqueued_commit = meta.enqueued_commit,
        .source_revision = meta.source_revision,
        .created = scheduler.clock.wall_ms(),
    }) catch |err| {
        gated.deinit(scheduler.gpa);
        return map_journal_error(err);
    };
    const created_run = switch (reg) {
        .existing => |ex| {
            gated.deinit(scheduler.gpa);
            return .{ .existing = ex.run };
        },
        .created => |c| c.run,
    };
    const created_plan = scheduler.create_workflow_plan(arena, &gated);
    gated.plan = created_plan;
    const index = scheduler.admit_gated(gated) catch |err| {
        if (created_plan != 0) scheduler.drop_workflow_plan(arena, created_plan);
        workflow_journal.delete_run_meta(scheduler.db, created_run) catch |del_err| {
            std.log.warn(
                "subagents: workflow run meta cleanup for {s} failed: {t}",
                .{ created_run, del_err },
            );
        };
        return err;
    };
    return .{ .started = index };
}

/// Admits `run` and stops at the first failed effect: a start whose row was not written
/// gets no runner, and `start` ends it.
fn admit(scheduler: *Scheduler, run: Run) Error!void {
    scheduler.limits_step();
    var effects: Effects = .{};
    try scheduler.actor.receive(.{ .admit = run }, scheduler.clock.wall_ms(), &effects);
    for (effects.slice()) |effect| try scheduler.run_effect(effect, null);
}

/// Reads updated limits (Settings and tree limits) and lets queued runs take newly free slots.
pub fn refresh_limits(scheduler: *Scheduler) Error!void {
    scheduler.limits_step();
    var effects: Effects = .{};
    try scheduler.actor.receive(.tick, scheduler.clock.wall_ms(), &effects);
    try scheduler.run_effects(&effects, null);
}

/// Reads the user's limits (kv `limits`: Settings > Subagents) and active tree limits (kv `trees`)
/// before the slots are filled, so a change holds at the next tick without a restart. A read
/// that fails keeps the limits that held.
fn limits_step(scheduler: *Scheduler) void {
    var buffer: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const value = limits_module.read(scheduler.db, fixed.allocator()) catch |err| {
        std.log.warn("subagents: the limits were not read: {t}", .{err});
        return;
    };
    scheduler.actor.config.slots_max = value.global;
    scheduler.actor.config.session_slots_max = value.session;
    scheduler.limits_loaded = true;
    scheduler.trees_step();
}

fn trees_step(scheduler: *Scheduler) void {
    var scratch: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer scratch.deinit();
    const existing = limits_module.trees_read(scheduler.db, scratch.allocator()) catch |err| {
        std.log.warn("subagents: the tree limits were not read: {t}", .{err});
        return;
    };
    if (existing.len == 0) {
        scheduler.actor.config.trees = &.{};
        _ = scheduler.trees_arena.reset(.retain_capacity);
        return;
    }
    var live_buf: [limits_module.TREES_MAX][]const u8 = undefined;
    var live_len: usize = 0;
    var has_plan = false;
    for (existing) |tree| {
        if (tree.plan != 0) has_plan = true;
        for (scheduler.actor.entries.items, 0..) |entry, i| {
            if (entry.run.state.terminal()) continue;
            if (std.mem.eql(u8, scheduler.actor.session_of(@intCast(i)), tree.root)) {
                live_buf[live_len] = tree.root;
                live_len += 1;
                break;
            }
        }
    }
    const now_ms = scheduler.clock.wall_ms();
    var planner_db: ?Db = null;
    defer if (planner_db) |*db| db.close();
    if (has_plan and scheduler.options.state_root.len > 0 and
        now_ms - scheduler.plans_at_ms >= limits_module.PLAN_CHECK_MS)
    {
        scheduler.plans_at_ms = now_ms;
        planner_db = open_planner_for_limits(scratch.allocator(), scheduler.options.state_root);
    }
    const plan_ended: ?limits_module.PlanEnded = if (planner_db) |*db|
        limits_module.PlanEnded.of_planner(db)
    else
        null;
    var next_arena: std.heap.ArenaAllocator = .init(scheduler.gpa);
    errdefer next_arena.deinit();
    const slots = limits_module.trees_step(
        scheduler.db,
        next_arena.allocator(),
        now_ms,
        live_buf[0..live_len],
        plan_ended,
    ) catch |err| {
        std.log.warn("subagents: the tree limits step failed: {t}", .{err});
        next_arena.deinit();
        return;
    };
    scheduler.trees_arena.deinit();
    scheduler.trees_arena = next_arena;
    scheduler.actor.config.trees = slots;
}

fn open_planner_for_limits(arena: std.mem.Allocator, root: []const u8) ?Db {
    const file = std.fs.path.join(arena, &.{ root, "planner.db" }) catch |err| {
        std.log.warn("subagents: planner.db path failed for tree limits: {t}", .{err});
        return null;
    };
    const path = arena.dupeSentinel(u8, file, 0) catch |err| {
        std.log.warn("subagents: planner.db path alloc failed for tree limits: {t}", .{err});
        return null;
    };
    var refusal: store.Refusal = .{};
    return store.open(.planner, path, .read_only, &refusal) catch |err| switch (err) {
        error.CantOpen => null,
        else => {
            std.log.warn("subagents: planner.db did not open for tree limits: {t}", .{err});
            return null;
        },
    };
}

/// Sends the run's update when what it shows changed since the last one.
fn publish_change(scheduler: *Scheduler, sink: UpdateSink, index: u32) void {
    const entry = &scheduler.actor.entries.items[index];
    const shown: actor_module.Shown = .of(&entry.run);
    if (entry.shown) |last| if (std.meta.eql(last, shown)) return;
    entry.shown = shown;
    sink.publish(&entry.run, scheduler.actor.session_of(index));
}

/// Flushes any deferred or failed row write so project.db holds the entry's current row
/// before a consumer sees its id. Never allows a run whose row has never reached project.db
/// or whose initial start/worktree row has not committed yet; already-started wakes still
/// proceed after attempting to persist.
pub fn ensure_persisted(scheduler: *Scheduler, index: u32, stage: []const u8) bool {
    assert(index < scheduler.actor.entries.items.len);
    const entry = &scheduler.actor.entries.items[index];
    if (entry.dirty or entry.unsaved or entry.saved == null) {
        scheduler.persist(index) catch |err| {
            std.log.warn(
                "subagents: {s} save of {s} failed: {t}",
                .{ stage, entry.run.id, err },
            );
            return entry.saved != null and entry.run.attempts > 1;
        };
        if (scheduler.options.updated) |sink| scheduler.publish_change(sink, index);
    }
    return entry.saved != null and (!entry.unsaved or entry.run.attempts > 1);
}

fn run_effect(scheduler: *Scheduler, effect: Effect, save_now: ?u32) Error!void {
    switch (effect) {
        .persist => |index| {
            const entry = &scheduler.actor.entries.items[index];
            const same_state = entry.saved == .running and entry.run.state == .running;
            if (save_now != index and same_state and entry.answer_unsaved == null) {
                // A tick writes it when the interval passes; a change of state writes it now. An
                // event never waits here for a held lock: the host loop serves each client.
                entry.dirty = true;
                if (scheduler.options.updated) |sink| scheduler.publish_change(sink, index);
                return;
            }
            if (scheduler.persist_busy_run == index) scheduler.persist_busy_run = null;
            scheduler.persist(index) catch |err| {
                if (err == error.Busy) scheduler.persist_busy_run = index;
                return err;
            };
            if (scheduler.options.updated) |sink| scheduler.publish_change(sink, index);
        },
        .prepare => |index| {
            const entry = &scheduler.actor.entries.items[index];
            if (!scheduler.ensure_persisted(index, "pre-prepare")) {
                entry.preparing = false;
                entry.dirty = true;
                return;
            }
            scheduler.options.preparer.begin(index, scheduler.actor.get(index));
        },
        .spawn => |index| {
            const entry = &scheduler.actor.entries.items[index];
            // A subagent runner reads its row from project.db at startup. Flush any deferred or
            // failed save first, and never spawn a run whose latest row is not committed.
            if (!scheduler.ensure_persisted(index, "pre-spawn")) {
                entry.run.state = .queued;
                entry.run.attempts -|= 1;
                entry.dirty = true;
                return;
            }
            if (entry.run.role == .workflow) {
                scheduler.run_workflow(index);
                return;
            }
            scheduler.options.runners.spawn(scheduler.actor.get(index));
        },
        .kill => |index| {
            if (scheduler.actor.get(index).role == .workflow) return;
            scheduler.options.runners.kill(scheduler.actor.get(index));
        },
        .end_notice => |index| {
            const row_busy = scheduler.persist_busy_run == index;
            if (row_busy) scheduler.persist_busy_run = null;
            scheduler.handle_end_notice(index, row_busy);
        },
        .nudge_notice => |index| try scheduler.tell_nudge(index),
        .idle_notice => |idle| try scheduler.tell_idle(idle.run, idle.minutes),
        .stall_notice => |index| try scheduler.tell_stall(index),
        .long_notice => |index| try scheduler.tell_long(index),
        .usage => |u| try scheduler.usage(u.run, u.point),
        .drift_notice => |d| try scheduler.tell_drift(d.run, d.text),
    }
}

/// Asks the limit plugins about a start. A run its session starts is `run_start`; a run
/// that another run starts is `start_subagent`. A `stop` at a start is a `refuse`.
fn start_gate(scheduler: *Scheduler, run: *Run) Error!void {
    const hook = scheduler.options.limit orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const by_session = std.mem.startsWith(u8, run.parent, actor_module.SESSION_PREFIX);
    const kind: limit_module.RequestKind = if (by_session) .run_start else .start_subagent;
    const session = if (by_session)
        run.parent[actor_module.SESSION_PREFIX.len..]
    else if (scheduler.actor.find(run.parent)) |parent|
        scheduler.actor.session_of(parent)
    else
        "";
    const input = try limit_module.input_of(arena, kind, .{
        .run = run.id,
        .session = session,
        .parent = run.parent,
        .subagent = run.name,
        .model = run.model,
        .task = run.task,
    }, null);
    const answers = try hook.ask(arena, input);
    const reasons = try scheduler.limit_record(arena, run.id, run.parent, kind, answers);
    switch (limit_module.strictest(answers)) {
        .@"continue" => {},
        .hold => {
            run.wait_kind = .limit;
            try run.set(scheduler.gpa, "error", reasons);
        },
        .stop, .refuse => {
            const len = @min(reasons.len, scheduler.refused_buffer.len);
            @memcpy(scheduler.refused_buffer[0..len], reasons[0..len]);
            scheduler.refused_len = @intCast(len);
            return error.LimitRefused;
        },
    }
}

/// Asks the limit plugins about the usage of `index`; after a model call a
/// `stop` or `hold` goes to the actor, and at the re-check of a held run a `stop` or a
/// `continue` (its release).
fn usage(scheduler: *Scheduler, index: u32, point: actor_module.UsagePoint) Error!void {
    const run = scheduler.actor.get(index);
    const call: run_module.Usage = switch (point) {
        .call => scheduler.actor.entries.items[index].last_call,
        .end, .hold => .{},
    };
    const now = scheduler.clock.wall_ms();
    const data: protocol.UsageData = .{
        .run = run.id,
        .session = scheduler.actor.session_of(index),
        .parent = run.parent,
        .subagent = run.name,
        .model = run.model,
        .point = switch (point) {
            .call => .call,
            .end => .end,
            .hold => .hold,
        },
        .call = count_of(call),
        .turns = run.turns,
        .wall_ms = if (run.started_ms > 0) @max(now - run.started_ms, 0) else 0,
        .run_total = count_of(run.usage()),
        .tree_total = count_of(scheduler.actor.tree_usage(index)),
    };
    const hook = scheduler.options.limit orelse return;
    var nested_arena: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer nested_arena.deinit();
    const kept = !scheduler.usage_arena_busy;
    scheduler.usage_arena_busy = true;
    defer if (kept) {
        _ = scheduler.usage_arena.reset(.{ .retain_with_limit = USAGE_ARENA_KEPT_BYTES_MAX });
        scheduler.usage_arena_busy = false;
    };
    const arena = if (kept) scheduler.usage_arena.allocator() else nested_arena.allocator();
    const input = try limit_module.input_of(arena, .usage, null, &data);
    const answers = try hook.ask(arena, input);
    const reasons = try scheduler.limit_record(arena, run.id, run.parent, .usage, answers);
    if (point == .end) return;
    // A held run is released by a `continue` and stays held by a `hold`.
    const act: actor_module.LimitAct = switch (limit_module.strictest(answers)) {
        .@"continue" => if (point == .hold) .release else return,
        .hold => if (point == .hold) return else .hold,
        .stop, .refuse => .stop,
    };
    try scheduler.send(.{ .limit = .{ .run = index, .act = act, .reason = reasons } });
}

/// Writes one audit row per answer and mails the parent every reason that is not a plain
/// `continue`. Returns those reasons, in `arena`.
fn limit_record(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    run_id: []const u8,
    parent: []const u8,
    kind: limit_module.RequestKind,
    answers: []const limit_module.Answer,
) Error![]const u8 {
    const now = scheduler.clock.wall_ms();
    for (answers) |answer| try limit_module.audit_write(
        scheduler.db,
        arena,
        now,
        run_id,
        kind,
        answer,
    );
    const reasons = try limit_module.reasons_text(arena, answers);
    if (reasons.len == 0) return reasons;
    const text = try arena.print(
        LIMIT_PREFIX ++ "{s} {t}: {s}",
        .{ run_id, kind, reasons },
    );
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .notice,
        .sender = db_module.SENDER_YMIR,
        .recipient = parent,
        .text = text,
    }, now);
    if (scheduler.options.ring) |r| r.ring(parent);
    return reasons;
}

/// Lets every claim of the ended run `index` go (kv `bus`) and rings the runs that its
/// release told: the next holders.
fn release_claims(scheduler: *Scheduler, index: u32) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const released = try db_module.claim_release(
        scheduler.db,
        arena_state.allocator(),
        scheduler.actor.get(index).id,
        "",
        scheduler.clock.wall_ms(),
    );
    if (scheduler.options.ring) |r| for (released.notes) |note| r.ring(note.to);
}

/// Writes the run row, with the kept answer whose write failed. A write that fails marks
/// the run unsaved, with one log line until a write reaches project.db again; the caller
/// gets the error.
pub fn persist(scheduler: *Scheduler, index: u32) Error!void {
    assert(index < scheduler.actor.entries.items.len);
    const entry = &scheduler.actor.entries.items[index];
    if (entry.answer_unsaved) |answer| assert(answer.len <= ANSWER_KEPT_BYTES_MAX);
    scheduler.status_refresh(index);
    db_module.run_put(
        scheduler.db,
        scheduler.gpa,
        &entry.run,
        scheduler.actor.session_of(index),
        entry.answer_unsaved,
    ) catch |err| {
        if (!entry.unsaved) std.log.warn(
            "subagents: run {s} ({t}) did not reach project.db: {t}; it is written again on a " ++
                "later tick",
            .{ entry.run.id, entry.run.state, err },
        );
        entry.unsaved = true;
        return err;
    };
    entry.unsaved = false;
    entry.dirty = false;
    entry.saved_ms = scheduler.clock.wall_ms();
    entry.saved = entry.run.state;
    if (entry.answer_unsaved) |answer| scheduler.actor.gpa.free(answer);
    entry.answer_unsaved = null;
}

/// Sets the status of `index` from its row and the facts only the host has: its start's git
/// work, a planned retry, a call to its parent. A change is saved with its time and recorded
/// as a `status` event.
fn status_refresh(scheduler: *Scheduler, index: u32) void {
    const entry = &scheduler.actor.entries.items[index];
    const run = &entry.run;
    // The first status is the request's own: the git work of the start comes after it.
    var facts: Status.Facts = .{
        .preparing = entry.preparing and run.phase != null,
        .retrying = run.retry_at != 0,
    };
    if (run.state == .sleeping and run.wait_kind == .reply) {
        const call = std.fmt.parseInt(i64, run.wait_arg, 10) catch 0;
        if (call > 0) facts.asks_parent = db_module.mail_went_to(
            scheduler.db,
            call,
            run.parent,
        ) catch |err| asks: {
            std.log.warn(
                "subagents: the call {d} of {s} was not read: {t}",
                .{ call, run.id, err },
            );
            break :asks false;
        };
    }
    const status = Status.status_of(run, facts);
    if (run.phase == status.phase and run.reason == status.reason) return;
    const now = scheduler.clock.wall_ms();
    run.phase = status.phase;
    run.reason = status.reason;
    run.phase_ms = now;
    var buffer: [STATUS_EVENT_BYTES_MAX]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    // A text past the buffer is cut: the event is a note, the row keeps the status.
    Status.write_text(&w, run, status) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    db_module.event_add(scheduler.db, now, run.id, .status, w.buffered()) catch |err| {
        std.log.warn("subagents: the status event of {s} was not written: {t}", .{ run.id, err });
    };
}

const STATUS_EVENT_BYTES_MAX = 256;

/// Records the end of run `index`: its state's name, with its error, or its result when it
/// ended done.
fn end_event_at(scheduler: *Scheduler, index: u32, at_ms: i64) Error!void {
    const run = scheduler.actor.get(index);
    const kind: db_module.EventKind = switch (run.state) {
        .done => .done,
        .failed => .failed,
        .cancelled => .cancelled,
        .died => .died,
        .queued, .running, .sleeping => return,
    };
    const text = if (run.state == .done) run.result else run.@"error";
    try db_module.event_add(scheduler.db, at_ms, run.id, kind, text);
}

/// What planner.db adds to an end notice: the plan progress (empty: none) and whether a
/// review run ended without its verdict.
const PlanFacts = struct {
    progress: []const u8 = "",
    unjudged: bool = false,
    verdict: ?db_module.ReviewVerdict = null,
};

/// The plan facts of `run`'s end notice, in `arena`; none when planner.db does not read
/// (the notice goes without them, and makes no claim about a verdict).
fn plan_facts(scheduler: *Scheduler, arena: std.mem.Allocator, run: *const Run) PlanFacts {
    const root = scheduler.options.state_root;
    if (root.len == 0) return .{};
    const file = std.fs.path.join(arena, &.{ root, "planner.db" }) catch return .{};
    const path = arena.dupeSentinel(u8, file, 0) catch return .{};
    var refusal: store.Refusal = .{};
    var db = store.open(.planner, path, .read_only, &refusal) catch |err| switch (err) {
        error.CantOpen => return .{},
        else => {
            std.log.warn("subagents: planner.db did not open for {s}: {t}", .{ run.id, err });
            return .{};
        },
    };
    defer db.close();
    var facts: PlanFacts = .{};
    facts.progress = progress.terminal_text(arena, db, run) catch |err| text: {
        std.log.warn("subagents: the plan progress of {s} was not read: {t}", .{ run.id, err });
        break :text "";
    };
    if (run.role == .reviewer or run.of.len > 0) {
        const verdict = planner.review_verdict(db, run.id) catch |err| verdict: {
            std.log.warn("subagents: the verdict of {s} was not read: {t}", .{ run.id, err });
            break :verdict null;
        };
        if (verdict) |given| {
            facts.unjudged = given == .none and run.of.len > 0;
            facts.verdict = switch (given) {
                .approve => .approve,
                .changes => .changes,
                .none => null,
            };
        }
        if (facts.verdict == null and run.of.len > 0) {
            const row = branch_ledger.get(scheduler.db, arena, run.of) catch |err| row: {
                std.log.warn(
                    "subagents: branch verdict for {s} was not read: {t}",
                    .{ run.of, err },
                );
                break :row null;
            };
            if (row) |found| {
                if (found.verdict) |branch_verdict| {
                    if (std.mem.eql(u8, found.verdict_run, run.id)) {
                        facts.unjudged = false;
                        facts.verdict = switch (branch_verdict) {
                            .approve => .approve,
                            .changes => .changes,
                        };
                    }
                }
            }
        }
    }
    return facts;
}

/// Formats a warning listing live direct/nested children still running under an ended parent
/// so the parent/main does not spawn duplicate agents for work already in flight.
fn live_children_warning(
    arena: std.mem.Allocator,
    actor: *const actor_module,
    parent_id: []const u8,
) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var count: u32 = 0;
    for (actor.entries.items) |entry| {
        const child = entry.run;
        if (!child.state.live()) continue;
        if (!std.mem.eql(u8, child.parent, parent_id)) continue;
        if (count == 0) {
            out.writer.writeAll(
                "Live children still running (do NOT spawn duplicate agents for the same work; " ++
                    "wait for them or cancel them first):\n",
            ) catch return error.OutOfMemory;
        }
        count += 1;
        if (count <= 16) {
            out.writer.print("- {s}", .{child.id}) catch return error.OutOfMemory;
            if (child.name.len > 0) {
                out.writer.print(" ({s})", .{child.name}) catch return error.OutOfMemory;
            }
            out.writer.print(" · {t}", .{child.state}) catch return error.OutOfMemory;
            if (child.wt_branch.len > 0) {
                out.writer.print(" · branch {s}", .{child.wt_branch}) catch {
                    return error.OutOfMemory;
                };
            }
            out.writer.writeByte('\n') catch return error.OutOfMemory;
        }
    }
    if (count > 16) {
        out.writer.print("... and {d} more live children\n", .{count - 16}) catch {
            return error.OutOfMemory;
        };
    }
    return out.written();
}
/// Sends the end notice of `index` to its parent as mail from `ymir`, a down notice to
/// each run that monitors it, rings them, and feeds `told` back to the actor.
fn tell(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    // The parent is a run id or `sup:<session>`: the session's own subagents report to it.
    // Past a parent that failed or died, the nearest live ancestor hears it.
    const recipient = scheduler.actor.report_to(index);
    // An answer that cannot be read does not stop the notice: it then has the result line.
    const stored = scheduler.answer_read(gpa, index) catch |err| stored: {
        std.log.warn("subagents: the answer of run {s} was not read: {t}", .{ run.id, err });
        break :stored null;
    };
    const answer = stored orelse try gpa.dupe(u8, "");
    defer gpa.free(answer);
    var progress_arena: std.heap.ArenaAllocator = .init(gpa);
    defer progress_arena.deinit();
    const progress_alloc = progress_arena.allocator();
    const facts = scheduler.plan_facts(progress_alloc, run);
    const snapshot = facts.progress;
    var prose: []const u8 = if (answer.len != 0) answer else run.result;
    if (run.role == .workflow) {
        if (run.state == .done and answer.len == 0) {
            if (db_module.result_get(scheduler.db, progress_alloc, run) catch |err| blk: {
                std.log.warn(
                    "subagents: workflow result_get for {s} failed: {t}",
                    .{ run.id, err },
                );
                break :blk null;
            }) |full_res| {
                if (full_res.len > 0) prose = full_res;
            }
        }
        const steps = workflow_journal.journal_load(
            scheduler.db,
            progress_alloc,
            run.id,
        ) catch |err| steps_err: {
            std.log.warn(
                "subagents: workflow journal load for {s} failed: {t}",
                .{ run.id, err },
            );
            break :steps_err &.{};
        };
        const meta = workflow_journal.load_run_meta(
            scheduler.db,
            progress_alloc,
            run.id,
        ) catch |err| meta_err: {
            std.log.warn(
                "subagents: workflow run meta load for {s} failed: {t}",
                .{ run.id, err },
            );
            break :meta_err null;
        };
        const ret_status: workflow_return_format.ReturnStatus = switch (run.state) {
            .done => .done,
            .cancelled => .cancelled,
            else => .failed,
        };
        var step_cause: []const u8 = "";
        var i = steps.len;
        while (i > 0) {
            i -= 1;
            const st = steps[i];
            if (st.state == .failed and st.cause != .none) {
                step_cause = @tagName(st.cause);
                break;
            }
        }
        const meta_rev: []const u8 = if (meta) |m| m.source_revision.to_sql() else "";
        const meta_commit: []const u8 = if (meta) |m| m.enqueued_commit else "";
        prose = try workflow_return_format.format_completion(progress_alloc, .{
            .run_id = run.id,
            .name = if (run.workflow_name.len > 0) run.workflow_name else run.name,
            .status = ret_status,
            .cause = step_cause,
            .source_revision = meta_rev,
            .enqueued_commit = meta_commit,
            .steps = steps,
            .result = if (run.state == .done) prose else "",
            .err = if (run.state != .done) run.@"error" else "",
        });
    }
    if (run.state != .done) {
        const live_note = try live_children_warning(progress_alloc, &scheduler.actor, run.id);
        if (live_note.len > 0) {
            prose = if (prose.len == 0)
                live_note
            else
                try std.mem.concat(progress_alloc, u8, &.{ prose, "\n\n", live_note });
        }
    }
    var event = child_end_event(progress_alloc, run);
    event.verdict = facts.verdict;
    const raw_text = try end_text_event(
        gpa,
        run,
        event,
        scheduler.actor.subtree_usage(index),
        if (snapshot.len == 0) prose else try std.mem.concat(
            progress_alloc,
            u8,
            &.{ snapshot, "\n\n", prose },
        ),
        facts.unjudged,
        scheduler.actor.config,
    );
    const text = if (run.role == .workflow and
        raw_text.len > workflow_return_format.RETURN_CAP_BYTES)
    capped: {
        defer gpa.free(raw_text);
        break :capped try workflow_return_format.cap_payload(gpa, run.id, raw_text);
    } else raw_text;
    defer gpa.free(text);
    const now = scheduler.clock.wall_ms();
    // A consultant's answer is its caller's tool result: the notice is read history, and
    // the ring still ends the caller's wait.
    const recipient_is_workflow = if (scheduler.actor.find(recipient)) |ri|
        scheduler.actor.get(ri).role == .workflow
    else
        false;
    const read = run.role == .consultant or recipient_is_workflow;
    const urgent = !read and end_urgent(run);
    const watchers = try db_module.monitors_of(scheduler.db, gpa, run.id);
    defer {
        for (watchers) |watcher| gpa.free(watcher);
        gpa.free(watchers);
    }
    const down = if (watchers.len != 0) try down_text(gpa, run) else "";
    defer if (watchers.len != 0) gpa.free(down);
    // The notices and the told mark go in one transaction so the mail and told flag stay
    // consistent on disk.
    try scheduler.db.begin_immediate();
    {
        errdefer scheduler.db.rollback();
        const notice: db_module.Mail = .{
            .event_kind = .child_end,
            .priority = .first,
            .child_end = event,
            .sender = db_module.SENDER_YMIR,
            .recipient = recipient,
            .text = text,
            .read = read,
            .urgent = urgent,
        };
        const mail_id = try db_module.mail_send(scheduler.db, notice, now);
        if (recipient_is_workflow) {
            var settle = try scheduler.db.prepare(
                "UPDATE mail SET delivered = ?2 WHERE id = ?1",
            );
            defer settle.finalize();
            try settle.bind_int(1, mail_id);
            try settle.bind_int(2, now);
            _ = try settle.step();
        }
        for (watchers) |watcher| {
            _ = try db_module.mail_send(scheduler.db, .{
                .event_kind = .notice,
                .sender = db_module.SENDER_YMIR,
                .recipient = watcher,
                .text = down,
            }, now);
        }
        db_module.run_told_mark(scheduler.db, run.id) catch |err| {
            const warning = "subagents: the told mark of run {s} did not reach project.db: {t}";
            std.log.warn(warning, .{ run.id, err });
        };
        try scheduler.db.commit();
    }
    // The rings follow the commit: a ring before the rows is a lost wake.
    if (scheduler.options.ring) |r| {
        r.ring(recipient);
        for (watchers) |watcher| r.ring(watcher);
    }
    if (scheduler.shutting_down) {
        const entry = &scheduler.actor.entries.items[index];
        entry.run.told = true;
        entry.end_notice_pending = false;
        return;
    }
    scheduler.send_end(.{ .told = .{ .run = index } });
}

/// Tells the parent of `index` that it drifts past twice a focus limit, as urgent mail from
/// `ymir`, and rings it. `text` names the signal and the task.
fn tell_drift(scheduler: *Scheduler, index: u32, text: []const u8) Error!void {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    const recipient = scheduler.actor.report_to(index);
    const notice = try gpa.print(
        coord_prompts.DRIFT_NOTICE_FMT,
        .{ run.id, run.drift, text, run.id },
    );
    defer gpa.free(notice);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .sender = db_module.SENDER_YMIR,
        .recipient = recipient,
        .text = notice,
        .urgent = true,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring(recipient);
}

/// Tells the parent of `index` that it said nothing for `STALL_MS` while no tool ran, as
/// urgent mail from `ymir`, and rings it.
fn tell_stall(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const recipient = scheduler.actor.report_to(index);
    const run = scheduler.actor.get(index);
    const notice = try gpa.print(coord_prompts.STALL_NOTICE_FMT, .{
        run.id,
        @divExact(Actor.STALL_MS, std.time.ms_per_min),
    });
    defer gpa.free(notice);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .sender = db_module.SENDER_YMIR,
        .recipient = recipient,
        .text = notice,
        .urgent = true,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring(recipient);
}

/// Tells the parent of `index` that the checks of its long running call showed no progress for
/// `LONG_QUIET_MS`, with the evidence, as urgent mail from `ymir` (as `tell_stall`).
fn tell_long(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const now_ms = scheduler.clock.wall_ms();
    const notice = try scheduler.actor.long_notice_text(gpa, index, now_ms);
    defer gpa.free(notice);
    const recipient = scheduler.actor.report_to(index);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .sender = db_module.SENDER_YMIR,
        .recipient = recipient,
        .text = notice,
        .urgent = true,
    }, now_ms);
    if (scheduler.options.ring) |r| r.ring(recipient);
}

/// Sends the nudge notice of `index` to its parent as mail from `ymir` and rings it. Not
/// urgent: the nudged turn may settle it.
fn tell_nudge(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    const recipient = scheduler.actor.report_to(index);
    const answer = (try scheduler.answer_read(gpa, index)) orelse try gpa.dupe(u8, "");
    defer gpa.free(answer);
    const trimmed = std.mem.trim(u8, answer, " \t\r\n");
    const text = try nudge_text(gpa, run, if (trimmed.len != 0) trimmed else "(no answer text)");
    defer gpa.free(text);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .notice,
        .notice_run = run.id,
        .sender = db_module.SENDER_YMIR,
        .recipient = recipient,
        .text = text,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring(recipient);
}

/// Writes the notice before latching the period, so a failed write is retried on a tick.
fn tell_idle(scheduler: *Scheduler, index: u32, minutes: i64) Error!void {
    const entry = &scheduler.actor.entries.items[index];
    const run = &entry.run;
    if (run.state != .running or entry.idle_notice_sent) return;
    if (entry.child_history == .unknown) {
        // On recovery only live rows are loaded. A finished child still counts as history.
        const has_child = try db_module.run_has_child(scheduler.db, run.id);
        entry.child_history = if (has_child) .some else .none;
    }
    if (entry.child_history != .some) return;
    const recipient = scheduler.actor.report_to(index);
    const name = if (run.name.len > 0) run.name else "subagent";
    const text = try scheduler.gpa.print(
        coord_prompts.IDLE_NOTICE_FMT,
        .{ name, run.id, minutes },
    );
    defer scheduler.gpa.free(text);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .notice,
        .priority = .first,
        .sender = db_module.SENDER_YMIR,
        .recipient = recipient,
        .text = text,
    }, scheduler.clock.wall_ms());
    entry.idle_notice_sent = true;
    if (scheduler.options.ring) |ring| ring.ring(recipient);
}

/// After a bell ring (or a slice): each sleeping run whose mail wait has a row wakes.
pub fn check_mail(scheduler: *Scheduler) Error!void {
    var buffer: [256]u8 = undefined;
    for (0..scheduler.actor.entries.items.len) |i| {
        const index: u32 = @intCast(i);
        const run = scheduler.actor.get(index);
        if (run.state != .sleeping) continue;
        const reply_to: i64 = switch (run.wait_kind) {
            .message => 0,
            .children => if (run.wait_any_child and run.role != .workflow) 0 else continue,
            .reply => std.fmt.parseInt(i64, run.wait_arg, 10) catch continue,
            .none, .subagent, .timer, .typed, .paused, .limit => continue,
        };
        const sender_filter = if (run.wait_kind == .message) run.wait_arg else "";
        const sender = (try db_module.mail_pending(
            scheduler.db,
            &buffer,
            run.id,
            sender_filter,
            reply_to,
        )) orelse continue;
        try scheduler.send(.{ .mail = .{ .run = index, .sender = sender, .reply_to = reply_to } });
    }
}

fn check_typed_waits(scheduler: *Scheduler) void {
    const now = scheduler.clock.wall_ms();
    for (0..scheduler.actor.entries.items.len) |i| {
        const index: u32 = @intCast(i);
        const run = scheduler.actor.get(index);
        if (run.state != .sleeping or run.wait_kind != .typed) continue;
        scheduler.check_typed_wait(index, now) catch |err| std.log.warn(
            "subagents: saved wait of run {d} was not checked: {t}",
            .{ index, err },
        );
    }
}

fn check_typed_wait(scheduler: *Scheduler, index: u32, now: i64) !void {
    const entry = &scheduler.actor.entries.items[index];
    const run = &entry.run;
    const remaining = @max(0, run.wait_until -| now);
    var memory: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const wake = try db_module.wait_interrupt(scheduler.db, arena, .{
        .recipient = run.id,
        .targets_json = run.wait_arg,
        .expired = remaining == 0,
        .saved = true,
    }, &entry.wait_mail_fingerprint);
    if (wake == null and remaining > 0) return;
    const events: []const typed_wait.Event = if (wake) |event|
        &.{typed_wait.Event.from_row(&event.row)}
    else
        &.{};
    const matched = if (wake) |event| event.matched else false;
    const keep_wait = wake != null and !matched and remaining > 0;
    var targets = try std.json.parseFromSliceLeaky(typed_wait.Targets, arena, run.wait_arg, .{});
    targets.delivery_call_id = 0;
    if (wake) |ready| {
        targets.handled_id = ready.row.id;
        if (ready.row.kind() == .call) targets.delivery_call_id = ready.row.id;
    }
    const arg = try std.json.Stringify.valueAlloc(arena, targets, .{});
    const result = typed_wait.Result.init(events, matched, remaining);
    var effects: Effects = .{};
    try scheduler.actor.receive(.{ .typed_wake = .{
        .run = index,
        .text = try result.wake_text(arena),
        .arg = arg,
        .keep_wait = keep_wait,
    } }, now, &effects);
    try scheduler.run_effects(&effects, null);
}

/// Whether this scheduler is the only live host serving `project.db`.
pub fn is_alone(scheduler: *const Scheduler) bool {
    return if (scheduler.options.alone) |check| check.alone() else true;
}

/// Every `ADOPT_CHECK_MS`: adopts the live rows that no entry holds when this host is alone.
fn adopt_due(scheduler: *Scheduler) void {
    const now = scheduler.clock.wall_ms();
    if (now < scheduler.adopt_at_ms) return;
    scheduler.adopt_at_ms = now + ADOPT_CHECK_MS;
    if (!scheduler.is_alone()) return;
    if (scheduler.adopt()) |_| {} else |err| std.log.warn(
        "subagents: the live rows were not adopted: {t}",
        .{err},
    );
}

pub const ModelChange = struct {
    model: []const u8,
    thinking: ?@import("../agent/thinking.zig").Level,
};

/// The request sender can command its descendants, but not a peer or another session's run.
pub fn commands(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    id: []const u8,
) Error!bool {
    if (sender.len == 0) return false;
    var current = id;
    for (0..actor_module.DEPTH_MAX) |_| {
        var row = try scheduler.db.prepare("SELECT parent FROM run WHERE id = ?1");
        defer row.finalize();
        try row.bind_text(1, current);
        if (!try row.step()) return false;
        const parent = row.column_text(0);
        if (std.mem.eql(u8, sender, parent)) return true;
        if (parent.len == 0 or std.mem.startsWith(u8, parent, "sup:")) return false;
        current = try arena.dupe(u8, parent);
    }
    return false;
}

/// A subagent reads its committed picks before the next request. There is no process restart.
pub fn change_model(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    id: []const u8,
    change: ModelChange,
) Error![]const u8 {
    // The user (a client's subagent picker) may change any subagent, as in the reference
    // (src/subagent_host/set_model.odin:114, user_set_model).
    const person = std.mem.eql(u8, sender, cleanup_module.PERSON);
    if (!person and !try scheduler.commands(arena, sender, id))
        return coord_prompts.CHANGE_MODEL_REFUSED;
    if (try scheduler.slot_label_model_refusal(arena, change.model)) |why| return why;
    if (scheduler.actor.find(id)) |index| {
        const run = scheduler.actor.get(index);
        const next = try changed_run(run, scheduler.gpa, change);
        const old = run.*;
        run.* = next;
        scheduler.persist(index) catch |err| {
            run.* = old;
            if (change.model.len > 0) scheduler.gpa.free(next.model);
            return err;
        };
        if (change.model.len > 0) scheduler.gpa.free(old.model);
        if (scheduler.options.updated) |sink|
            sink.publish(run, scheduler.actor.session_of(index));
    } else {
        // Do not adopt an ended run or change its answer, tree, or session.
        var row = try scheduler.db.prepare("SELECT data, session FROM run WHERE id = ?1");
        defer row.finalize();
        try row.bind_text(1, id);
        if (!try row.step()) return "no such run";
        const old = try Run.decode(arena, row.column_text(0));
        const session = try arena.dupe(u8, row.column_text(1));
        const next = try changed_run(&old, arena, change);
        try db_module.run_put(scheduler.db, arena, &next, session, null);
    }
    return "";
}

/// Gives run `id` the name `name`. "" when done, else why not. The sender is the user or a
/// run that commands `id`, as for a model change.
pub fn rename(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    id: []const u8,
    name: []const u8,
) Error![]const u8 {
    assert(name.len > 0);
    const person = std.mem.eql(u8, sender, cleanup_module.PERSON);
    if (!person and !try scheduler.commands(arena, sender, id))
        return coord_prompts.RENAME_REFUSED;
    if (scheduler.actor.find(id)) |index| {
        const run = scheduler.actor.get(index);
        const next = try scheduler.gpa.dupe(u8, name);
        const old = run.name;
        run.name = next;
        scheduler.persist(index) catch |err| {
            run.name = old;
            scheduler.gpa.free(next);
            return err;
        };
        scheduler.gpa.free(old);
        if (scheduler.options.updated) |sink|
            sink.publish(run, scheduler.actor.session_of(index));
    } else {
        // An ended run keeps its answer, tree and session; only its name changes.
        var row = try scheduler.db.prepare("SELECT data, session FROM run WHERE id = ?1");
        defer row.finalize();
        try row.bind_text(1, id);
        if (!try row.step()) return "no such run";
        var next = try Run.decode(arena, row.column_text(0));
        const session = try arena.dupe(u8, row.column_text(1));
        next.name = name;
        try db_module.run_put(scheduler.db, arena, &next, session, null);
    }
    return "";
}

/// Transfers ownership of run `id` from its current parent `sender` to live run `to` in the
/// same session tree. "" when done, else why not.
pub fn give(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    id: []const u8,
    to: []const u8,
) Error![]const u8 {
    if (id.len == 0) return coord_prompts.GIVE_NEEDS_ID;
    if (to.len == 0) return coord_prompts.GIVE_NEEDS_TO;
    if (std.mem.eql(u8, id, to)) return arena.print(coord_prompts.GIVE_SELF_FMT, .{id});

    var x_parent: []const u8 = "";
    var x_session: []const u8 = "";
    var x_data: []const u8 = "";
    var x_state: run_module.State = .queued;
    {
        var row = try scheduler.db.prepare(
            "SELECT parent, state, session, data FROM run WHERE id = ?1",
        );
        defer row.finalize();
        try row.bind_text(1, id);
        if (!try row.step()) return arena.print(coord_prompts.GIVE_NO_SUCH_RUN_FMT, .{id});
        x_parent = try arena.dupe(u8, row.column_text(0));
        x_state = std.meta.stringToEnum(run_module.State, row.column_text(1)) orelse
            return error.BadRow;
        x_session = try arena.dupe(u8, row.column_text(2));
        x_data = try arena.dupe(u8, row.column_text(3));
    }
    if (!std.mem.eql(u8, x_parent, sender)) {
        return arena.print(coord_prompts.GIVE_NOT_PARENT_FMT, .{id});
    }

    var o_state: run_module.State = .queued;
    var o_session: []const u8 = "";
    {
        var row = try scheduler.db.prepare("SELECT state, session FROM run WHERE id = ?1");
        defer row.finalize();
        try row.bind_text(1, to);
        if (!try row.step()) return arena.print(coord_prompts.GIVE_NO_SUCH_TARGET_FMT, .{to});
        o_state = std.meta.stringToEnum(run_module.State, row.column_text(0)) orelse
            return error.BadRow;
        o_session = try arena.dupe(u8, row.column_text(1));
    }
    if (!o_state.live()) {
        return arena.print(coord_prompts.GIVE_TARGET_NOT_LIVE_FMT, .{ to, o_state });
    }
    if (x_session.len == 0) x_session = try scheduler.session_of_db(arena, id);
    if (o_session.len == 0) o_session = try scheduler.session_of_db(arena, to);
    if (x_session.len == 0 or o_session.len == 0 or !std.mem.eql(u8, x_session, o_session)) {
        return arena.print(coord_prompts.GIVE_OTHER_TREE_FMT, .{ to, id });
    }

    // Walk `to`'s ancestors to prevent a cycle (`to` must not be a descendant of `id`).
    var cur: []const u8 = to;
    for (0..actor_module.DEPTH_MAX) |_| {
        if (std.mem.eql(u8, cur, id)) {
            return arena.print(coord_prompts.GIVE_DESCENDANT_FMT, .{ id, to });
        }
        var row = try scheduler.db.prepare("SELECT parent FROM run WHERE id = ?1");
        defer row.finalize();
        try row.bind_text(1, cur);
        if (!try row.step()) break;
        const parent = row.column_text(0);
        if (parent.len == 0 or std.mem.startsWith(u8, parent, actor_module.SESSION_PREFIX)) break;
        cur = try arena.dupe(u8, parent);
    }

    // Ensure `to` is in memory if live so `actor.session_of(index)` resolves through `to`.
    _ = try scheduler.find_or_adopt(to);
    if (scheduler.actor.find(id)) |index| {
        const run = scheduler.actor.get(index);
        const next_parent = try scheduler.gpa.dupe(u8, to);
        const old_parent = run.parent;
        run.parent = next_parent;
        scheduler.persist(index) catch |err| {
            run.parent = old_parent;
            scheduler.gpa.free(next_parent);
            return err;
        };
        scheduler.gpa.free(old_parent);
        if (scheduler.options.updated) |sink|
            sink.publish(run, scheduler.actor.session_of(index));
    } else {
        var next = try Run.decode(arena, x_data);
        next.parent = to;
        try db_module.run_put(scheduler.db, arena, &next, x_session, null);
    }

    const notice = try arena.print(
        coord_prompts.GIVE_NOTICE_FMT,
        .{ sender, id, x_state },
    );
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .notice,
        .sender = db_module.SENDER_YMIR,
        .recipient = to,
        .text = notice,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring(to);
    return "";
}

fn session_of_db(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    id: []const u8,
) Error![]const u8 {
    var cur = id;
    for (0..actor_module.DEPTH_MAX) |_| {
        var row = try scheduler.db.prepare("SELECT parent FROM run WHERE id = ?1");
        defer row.finalize();
        try row.bind_text(1, cur);
        if (!try row.step()) return "";
        const parent = row.column_text(0);
        if (std.mem.startsWith(u8, parent, actor_module.SESSION_PREFIX)) {
            return arena.dupe(u8, parent[actor_module.SESSION_PREFIX.len..]);
        }
        if (parent.len == 0) return "";
        cur = try arena.dupe(u8, parent);
    }
    return "";
}

/// Checks whether cancelling run `index` requires `force=true` and a non-empty `reason`.
/// Runs with 0 turns and 0 commits ahead of base cancel freely; internal cancels bypass the guard.
pub fn check_cancel_guard(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    index: u32,
    mode: CancelMode,
    reason: []const u8,
) Error!CancelGuard {
    if (mode == .internal) return .{};
    const run = scheduler.actor.get(index);
    const io = scheduler.options.io orelse std.Io.Threaded.global_single_threaded.io();
    const work = try cancel_git_work(arena, io, run);
    if (run.turns == 0 and work.commits == 0) return .{};

    const trimmed = std.mem.trim(u8, reason, " \t\r\n");
    if (mode != .forced or trimmed.len == 0) {
        return .{
            .refusal = try arena.print(
                coord_prompts.CANCEL_GUARD_REFUSAL_FMT,
                .{ run.id, run.turns, work.commits, run.id },
            ),
        };
    }
    const recorded = if (work.tip.len > 0 and run.wt_branch.len > 0)
        try arena.print("{s} (branch {s}, tip {s})", .{ trimmed, run.wt_branch, work.tip })
    else if (work.tip.len > 0)
        try arena.print("{s} (tip {s})", .{ trimmed, work.tip })
    else
        trimmed;
    return .{ .reason = recorded, .tip = work.tip };
}

const GitWork = struct { commits: u32 = 0, tip: []const u8 = "" };

fn cancel_git_work(
    arena: std.mem.Allocator,
    io: std.Io,
    run: *const Run,
) error{OutOfMemory}!GitWork {
    if (run.wt_path.len == 0 and run.wt_branch.len == 0) return .{};
    const dir = if (run.wt_path.len > 0) run.wt_path else run.cwd;
    if (dir.len == 0) return .{};
    const target = if (run.wt_path.len > 0) "HEAD" else run.wt_branch;
    const rev_arg = try arena.print("{s}^{{commit}}", .{target});
    const tip_raw = try git_exec.git(arena, io, dir, &.{ "rev-parse", "--verify", rev_arg });
    const tip = if (tip_raw) |raw| std.mem.trim(u8, raw, " \t\r\n") else "";
    if (run.wt_base.len > 0) {
        const range = try arena.print("{s}..{s}", .{ run.wt_base, target });
        if (try git_exec.git(arena, io, dir, &.{ "rev-list", "--count", range })) |raw| {
            const count = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\r\n"), 10) catch 0;
            return .{ .commits = count, .tip = tip };
        }
        return .{ .commits = 0, .tip = tip };
    }
    if (run.wt_path.len > 0) {
        if (try git_facts.read(arena, io, run.wt_path)) |facts| {
            return .{
                .commits = facts.ahead orelse 0,
                .tip = if (tip.len > 0) tip else facts.head,
            };
        }
    }
    return .{ .commits = 0, .tip = tip };
}

const SlotProviderAlias = enum(u8) {
    anthropic,

    const BY_ID: std.StaticStringMap(SlotProviderAlias) = .initComptime(.{
        .{ "anthropic", .anthropic },
    });
};

fn slot_label_model_refusal(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    model: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (model.len == 0) return null;
    const slash = std.mem.findScalar(u8, model, '/') orelse return null;
    const provider = model[0..slash];
    const model_id = model[slash + 1 ..];
    if (provider.len == 0 or model_id.len == 0) return null;
    if (credential_pool.is_known_provider(provider)) return null;

    var hint: ?credential_pool.SlotProviderHint = null;
    if (scheduler.options.failover) |fo| {
        if (fo.pool.get_slot(arena, provider) catch null) |slot| {
            hint = .{ .provider = slot.provider, .kind = slot.kind };
        }
    } else if (scheduler.options.state_root.len > 0) {
        if (scheduler.slot_lookup_db == null) {
            if (try credential_pool.open_read_only_pool(
                arena,
                scheduler.options.state_root,
            )) |pool_db| {
                scheduler.slot_lookup_db = pool_db;
                scheduler.slot_lookup_opens += 1;
            }
        }
        if (scheduler.slot_lookup_db) |pool_db| {
            hint = try credential_pool.slot_provider_from_db(arena, pool_db, provider);
        }
    }
    const found = hint orelse return null;
    const suggested = if (SlotProviderAlias.BY_ID.get(found.provider) == .anthropic and
        found.kind == .oauth_sub)
        "claude-subscription"
    else
        found.provider;
    if (std.mem.eql(u8, provider, found.provider) or std.mem.eql(u8, provider, suggested)) {
        return null;
    }
    return try std.fmt.allocPrint(
        arena,
        coord_prompts.SLOT_LABEL_MODEL_REFUSAL_FMT,
        .{ provider, suggested, model_id },
    );
}

fn changed_run(
    run: *const Run,
    gpa: std.mem.Allocator,
    change: ModelChange,
) error{OutOfMemory}!Run {
    var next = run.*;
    if (change.model.len > 0) next.model = try gpa.dupe(u8, change.model);
    if (change.thinking) |level| {
        next.thinking = .from(level);
        next.thinking_from = .start_subagent;
    }
    return next;
}

const FailoverOutcome = union(enum) {
    none,
    rotated,
    all_exhausted: []u8,
};

fn split_model_spec(spec: []const u8) struct { provider: []const u8, model: []const u8 } {
    if (std.mem.findScalar(u8, spec, '/')) |slash| {
        return .{ .provider = spec[0..slash], .model = spec[slash + 1 ..] };
    }
    return .{ .provider = spec, .model = "" };
}

fn report_provider_failure(
    pool: *credential_pool.CredentialPool,
    arena: std.mem.Allocator,
    provider: []const u8,
    batch: []const u8,
    cause: run_module.EndCause,
    err_text: []const u8,
    now_ms: i64,
) void {
    if (provider.len == 0) return;
    const slots = pool.list_slots(arena, provider) catch |err| {
        std.log.warn("subagents: list_slots for {s} failed: {t}", .{ provider, err });
        return;
    };
    const limit_kind: credential_pool.LimitKind = switch (cause) {
        .login => .auth_required,
        .quota => .window_5h,
        else => return,
    };
    const until_ms: ?i64 = if (limit_kind == .window_5h)
        now_ms + credential_pool.WINDOW_5H_MS
    else
        null;
    var reported: u32 = 0;
    for (slots) |slot| {
        if (!slot.enabled) continue;
        if (batch.len > 0 and slot.batch.len > 0 and !std.mem.eql(u8, slot.batch, batch)) {
            continue;
        }
        pool.report_limit(slot.id, limit_kind, until_ms, now_ms, err_text) catch |err| {
            std.log.warn("subagents: report_limit for {s} failed: {t}", .{ slot.id, err });
            continue;
        };
        reported += 1;
    }
    if (reported == 0 and batch.len > 0) {
        for (slots) |slot| {
            if (!slot.enabled) continue;
            pool.report_limit(slot.id, limit_kind, until_ms, now_ms, err_text) catch |err| {
                std.log.warn("subagents: report_limit for {s} failed: {t}", .{ slot.id, err });
                continue;
            };
        }
    }
}

fn format_exhausted_targets(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    pool: *credential_pool.CredentialPool,
    policy: *const credential_pool.SettingsRoutingPolicy,
    routing_intent: ?*const credential_pool.RoutingIntent,
    ex: credential_pool.Exhausted,
    dropped_by_cap: u32,
    now_ms: i64,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("all configured failover targets exhausted") catch return error.OutOfMemory;

    var targets: [credential_pool.FAILOVER_TARGETS_MAX]credential_pool.FailoverTarget = undefined;
    var targets_len: usize = 0;
    if (routing_intent) |intent| {
        if (intent.preferred_targets.len > 0) {
            for (intent.preferred_targets) |pref| {
                if (targets_len >= targets.len) break;
                targets[targets_len] = .{
                    .provider = pref.provider,
                    .model = pref.model,
                    .effort = pref.effort,
                    .batch = if (pref.batch.len > 0) pref.batch else intent.batch,
                };
                targets_len += 1;
            }
        } else if (intent.profile.len > 0) {
            for (policy.profiles) |profile| {
                if (!std.mem.eql(u8, profile.name, intent.profile)) continue;
                for (profile.targets) |t| {
                    if (targets_len >= targets.len) break;
                    targets[targets_len] = t;
                    targets_len += 1;
                }
                break;
            }
        }
    }
    if (targets_len == 0) {
        for (policy.default_targets) |t| {
            if (targets_len >= targets.len) break;
            targets[targets_len] = t;
            targets_len += 1;
        }
    }

    if (targets_len > 0) {
        w.writeAll(" (") catch return error.OutOfMemory;
        for (targets[0..targets_len], 0..) |t, i| {
            if (i > 0) w.writeAll("; ") catch return error.OutOfMemory;
            if (t.model.len > 0) {
                w.print("{s}/{s}@{s}", .{ t.provider, t.model, @tagName(t.effort) }) catch
                    return error.OutOfMemory;
            } else {
                w.print("{s}@{s}", .{ t.provider, @tagName(t.effort) }) catch
                    return error.OutOfMemory;
            }
            const status_label = target_exhausted_reason(pool, arena, t, now_ms);
            w.print(": {s}", .{status_label}) catch return error.OutOfMemory;
        }
        w.writeAll(")") catch return error.OutOfMemory;
    } else if (dropped_by_cap > 0) {
        w.print(" ({d} target(s) blocked by safety cap)", .{dropped_by_cap}) catch
            return error.OutOfMemory;
    }

    if (ex.next_available_ms > 0) {
        w.print("; earliest next_available_ms={d}", .{ex.next_available_ms}) catch
            return error.OutOfMemory;
    } else {
        w.writeAll("; earliest next_available_ms=none") catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn target_exhausted_reason(
    pool: *credential_pool.CredentialPool,
    arena: std.mem.Allocator,
    target: credential_pool.FailoverTarget,
    now_ms: i64,
) []const u8 {
    const slots = pool.list_slots(arena, target.provider) catch return "unavailable";
    var matched: u32 = 0;
    var saw_auth = false;
    var saw_window = false;
    var saw_cooldown = false;
    for (slots) |slot| {
        if (!slot.enabled) continue;
        if (target.batch.len > 0 and slot.batch.len > 0 and
            !std.mem.eql(u8, slot.batch, target.batch))
        {
            continue;
        }
        matched += 1;
        if (slot.auth_failed) saw_auth = true;
        if (slot.window_exhausted_until_ms > now_ms) saw_window = true;
        if (slot.cooldown_until_ms > now_ms) saw_cooldown = true;
    }
    if (matched == 0) return "no_slot";
    if (saw_window) return "window_5h";
    if (saw_cooldown) return "cooldown";
    if (saw_auth) return "auth_required";
    return "blocked_by_cap";
}

fn try_failover(
    scheduler: *Scheduler,
    index: u32,
    cause: run_module.EndCause,
    err_text: []const u8,
    now_ms: i64,
) Error!FailoverOutcome {
    const cfg = scheduler.options.failover orelse return .none;
    if (cause != .login and cause != .quota) return .none;
    if (index >= scheduler.actor.entries.items.len) return .none;
    const run = scheduler.actor.get(index);
    if (run.state != .running) return .none;

    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var resolved_intent: ?credential_pool.RoutingIntent = if (cfg.routing_intent) |resolver|
        try resolver.resolve(arena, run)
    else
        null;
    if (resolved_intent == null and cfg.default_batch.len > 0) {
        resolved_intent = .{ .batch = cfg.default_batch };
    }
    const active_batch = if (resolved_intent) |intent|
        if (intent.batch.len > 0) intent.batch else cfg.default_batch
    else
        cfg.default_batch;

    const current_spec = split_model_spec(run.model);
    report_provider_failure(
        cfg.pool,
        arena,
        current_spec.provider,
        active_batch,
        cause,
        err_text,
        now_ms,
    );

    if (run.restarts >= cfg.max_rotations) {
        const msg = try scheduler.gpa.print(
            "failover rotation limit ({d}) reached after {t}: {s}",
            .{ cfg.max_rotations, cause, err_text },
        );
        return .{ .all_exhausted = msg };
    }

    var effective_policy = cfg.policy.*;
    var db_views: [credential_pool.FAILOVER_TARGETS_MAX]credential_pool.FailoverTarget = undefined;
    var db_targets: []credential_pool.OwnedFailoverTarget = &.{};
    defer credential_pool.free_owned_targets(arena, db_targets);
    if (effective_policy.default_targets.len == 0 and
        resolved_intent == null and
        current_spec.provider.len > 0 and
        current_spec.model.len > 0)
    {
        var key_buf: [credential_pool.ID_BYTES_MAX]u8 = undefined;
        const cur_effort = run.thinking.level_of() orelse .medium;
        if (credential_pool.model_effort_key(
            &key_buf,
            current_spec.model,
            cur_effort,
        )) |key| {
            db_targets = cfg.pool.get_failover_targets(arena, .model_effort, key) catch &.{};
            const count = @min(db_targets.len, db_views.len);
            for (0..count) |i| db_views[i] = db_targets[i].view();
            effective_policy.default_targets = db_views[0..count];
        } else |_| {}
    }

    const intent_ptr: ?*const credential_pool.RoutingIntent = if (resolved_intent) |*ri|
        ri
    else
        null;
    var routing = credential_pool.resolve_routing(
        &effective_policy,
        intent_ptr,
        cfg.pool,
        scheduler.gpa,
        now_ms,
    ) catch |err| {
        std.log.warn("subagents: credential_pool.resolve_routing failed: {t}", .{err});
        return .none;
    };
    defer routing.deinit(scheduler.gpa);

    switch (routing.selection) {
        .selected => |*route| {
            cfg.pool.release(route.slot.id) catch |err| {
                std.log.warn("subagents: pool release after route pick failed: {t}", .{err});
            };
            const new_model = if (route.model.len > 0)
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ route.provider, route.model })
            else
                route.provider;
            const old_effort = run.thinking.level_of();
            const old_label = if (old_effort) |e|
                try std.fmt.allocPrint(arena, "{s}@{s}", .{ run.model, @tagName(e) })
            else
                run.model;
            const new_label = try std.fmt.allocPrint(
                arena,
                "{s}@{s}",
                .{ new_model, @tagName(route.effort) },
            );
            const reason_label = if (cause == .login) "login" else "quota";
            const notice = try std.fmt.allocPrint(
                arena,
                "rotated {s} -> {s} ({s})",
                .{ old_label, new_label, reason_label },
            );

            const next = try changed_run(run, scheduler.gpa, .{
                .model = new_model,
                .thinking = route.effort,
            });
            const old_model_owned = run.model;
            run.* = next;
            scheduler.gpa.free(old_model_owned);

            const resume_prompt = try std.fmt.allocPrint(
                arena,
                "Continue after automatic failover: {s}",
                .{notice},
            );
            try run.set(scheduler.gpa, "note", notice);
            try run.set(scheduler.gpa, "resume_text", resume_prompt);
            try run.set(scheduler.gpa, "error", "");
            run.cause = cause;
            run.restarts += 1;
            run.ended_ms = 0;
            run.nudged = false;
            run.no_done_nudged = false;
            run.resume_task = false;
            run.state = .queued;
            run.retry_at = 0;
            run.wait_kind = .none;
            run.wait_any_child = false;
            run.wait_until = 0;
            scheduler.actor.entries.items[index].spoke = false;
            scheduler.actor.entries.items[index].tick_ms = 0;

            try scheduler.persist(index);
            if (scheduler.options.updated) |sink| {
                sink.publish(run, scheduler.actor.session_of(index));
            }
            _ = try db_module.mail_send(scheduler.db, .{
                .event_kind = .notice,
                .notice_run = run.id,
                .sender = db_module.SENDER_YMIR,
                .recipient = run.parent,
                .text = notice,
            }, now_ms);
            if (scheduler.options.ring) |r| r.ring(run.parent);

            var spawn_effects: Effects = .{};
            try scheduler.actor.receive(.tick, now_ms, &spawn_effects);
            try scheduler.run_effects(&spawn_effects, index);
            return .rotated;
        },
        .all_exhausted => |ex| {
            const msg = try format_exhausted_targets(
                scheduler.gpa,
                arena,
                cfg.pool,
                &effective_policy,
                intent_ptr,
                ex,
                routing.dropped_by_cap,
                now_ms,
            );
            return .{ .all_exhausted = msg };
        },
    }
}

/// The entry of run `id`. A live row that no entry holds is adopted first, so a cancel or
/// a resume finds it. Null: no live run has this id.
pub fn find_or_adopt(scheduler: *Scheduler, id: []const u8) Error!?u32 {
    if (scheduler.actor.find(id)) |index| return index;
    if (!scheduler.is_alone()) return null;
    _ = try scheduler.adopt();
    return scheduler.actor.find(id);
}

/// Explicit resume also finds failed shared-tree runs and runs with a retained checkout.
/// A tick does not adopt these rows or start them on its own.
pub fn find_for_resume(scheduler: *Scheduler, id: []const u8) Error!?u32 {
    if (try scheduler.find_or_adopt(id)) |index| return index;
    if (!scheduler.is_alone()) return null;
    var row = try scheduler.db.prepare(
        "SELECT data FROM run WHERE id = ?1 AND state IN ('done','failed','cancelled','died') " ++
            "AND json_extract(data, '$.cleanup') <> 'deleted' " ++
            "AND ((state = 'failed' AND json_extract(data, '$.worktree') = 0) OR " ++
            "json_extract(data, '$.cleanup') IN ('waiting', 'asked', 'approved') OR " ++
            "json_extract(data, '$.wt_ref') <> '' OR " ++
            "json_extract(data, '$.wt_saved_path') <> '' OR json_extract(data, '$.wt_restoring') = 1)",
    );
    defer row.finalize();
    try row.bind_text(1, id);
    if (!try row.step()) return null;
    if (scheduler.actor.entries.items.len >= actor_module.RUNS_MAX) return error.RunsFull;
    var run = try Run.decode(scheduler.gpa, row.column_text(0));
    errdefer run.deinit(scheduler.gpa);
    const index: u32 = @intCast(scheduler.actor.entries.items.len);
    try scheduler.actor.entries.append(scheduler.gpa, .{ .run = run, .saved = run.state });
    return index;
}

/// True when `gated` names a reusable Tier-1 (project), Tier-2 (user), or Tier-3 (bundled)
/// workflow template rather than an ad-hoc singleton inline workflow.
fn is_reusable_workflow_template(scheduler: *Scheduler, gated: *const Run) Error!bool {
    if (project_workflows.is_bundled_name(gated.workflow_name)) return true;
    if (project_workflows.is_template_path_for_name(
        gated.workflow_path,
        gated.workflow_name,
    )) return true;
    const io = scheduler.options.io orelse std.Io.Threaded.global_single_threaded.io();
    const primary_ws = if (gated.cwd.len > 0) gated.cwd else scheduler.options.project_root;
    if (try project_workflows.is_template_name(
        scheduler.gpa,
        io,
        primary_ws,
        scheduler.options.home,
        gated.workflow_name,
    )) return true;
    if (gated.cwd.len > 0 and scheduler.options.project_root.len > 0 and
        !std.mem.eql(u8, gated.cwd, scheduler.options.project_root))
    {
        return try project_workflows.is_template_name(
            scheduler.gpa,
            io,
            scheduler.options.project_root,
            "",
            gated.workflow_name,
        );
    }
    return false;
}

/// True when a live workflow run in memory or project.db already uses `name`.
fn has_live_workflow_name(scheduler: *Scheduler, name: []const u8) Error!bool {
    for (scheduler.actor.entries.items) |entry| {
        if (entry.run.role == .workflow and entry.run.state.live() and
            std.mem.eql(u8, entry.run.workflow_name, name))
        {
            return true;
        }
    }
    var stmt = try scheduler.db.prepare(
        "SELECT id FROM run WHERE state IN ('queued', 'running', 'sleeping') " ++
            "AND json_extract(data, '$.role') = 'workflow' " ++
            "AND json_extract(data, '$.workflow_name') = ?1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    while (try stmt.step()) {
        const id = stmt.column_text(0);
        if (scheduler.actor.find(id)) |idx| {
            if (!scheduler.actor.get(idx).state.live()) continue;
        }
        return true;
    }
    return false;
}

/// Resolves a workflow reference (run id or workflow name) among `sender`'s descendants.
pub fn find_workflow_ref(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    ref: []const u8,
) Error!?u32 {
    if (ref.len == 0 or sender.len == 0) return null;
    const person = std.mem.eql(u8, sender, cleanup_module.PERSON);
    if (scheduler.actor.find(ref)) |index| {
        if (scheduler.actor.get(index).role == .workflow and
            (person or try scheduler.commands(arena, sender, ref)))
        {
            return index;
        }
    }
    // Search in-memory entries by workflow_name among sender's descendants (newest first).
    var best: ?u32 = null;
    var best_created: i64 = std.math.minInt(i64);
    for (scheduler.actor.entries.items, 0..) |entry, i| {
        if (entry.run.role != .workflow) continue;
        if (!std.mem.eql(u8, entry.run.workflow_name, ref)) continue;
        if (!person and !try scheduler.commands(arena, sender, entry.run.id)) continue;
        if (best == null or entry.run.created_ms >= best_created) {
            best = @intCast(i);
            best_created = entry.run.created_ms;
        }
    }
    if (best) |index| return index;

    // Fallback to project.db by id or workflow_name (newest first, descendants of sender only).
    var stmt = try scheduler.db.prepare(
        "SELECT id, data FROM run WHERE json_extract(data, '$.role') = 'workflow' " ++
            "AND (id = ?1 OR json_extract(data, '$.workflow_name') = ?1) " ++
            "ORDER BY created DESC",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, ref);
    while (try stmt.step()) {
        const candidate_id = stmt.column_text(0);
        if (!person and !try scheduler.commands(arena, sender, candidate_id)) continue;
        if (scheduler.actor.find(candidate_id)) |existing| return existing;
        if (scheduler.actor.entries.items.len >= actor_module.RUNS_MAX) return error.RunsFull;
        var run = try Run.decode(scheduler.gpa, stmt.column_text(1));
        errdefer run.deinit(scheduler.gpa);
        const index: u32 = @intCast(scheduler.actor.entries.items.len);
        try scheduler.actor.entries.append(scheduler.gpa, .{ .run = run, .saved = run.state });
        return index;
    }
    return null;
}

fn runtime_exec_mode(mode: run_module.ExecMode) workflow_runtime.ExecMode {
    return switch (mode) {
        .subagents => .subagents,
        .inline_local => .inline_local,
        .inline_background => .inline_background,
    };
}

fn clone_inline_stage(
    gpa: std.mem.Allocator,
    stage: workflow_runtime.InlineStage,
) error{OutOfMemory}!workflow_runtime.InlineStage {
    const step_key = try gpa.dupe(u8, stage.step_key);
    errdefer gpa.free(step_key);
    const task = try gpa.dupe(u8, stage.task);
    errdefer gpa.free(task);
    const name = try gpa.dupe(u8, stage.name);
    errdefer gpa.free(name);
    const args_json = try gpa.dupe(u8, stage.args_json);
    return .{
        .step_seq = stage.step_seq,
        .stage_index = stage.stage_index,
        .step_key = step_key,
        .verb = stage.verb,
        .kind = stage.kind,
        .task = task,
        .name = name,
        .args_json = args_json,
    };
}

/// Returns the currently yielded inline stage for `workflow_id`, or `null` when none is open.
pub fn active_inline_stage(
    scheduler: *const Scheduler,
    workflow_id: []const u8,
) ?*const workflow_runtime.InlineStage {
    for (scheduler.inline_stages.items) |*item| {
        if (std.mem.eql(u8, item.workflow_id, workflow_id)) return &item.stage;
    }
    return null;
}

/// Returns the bound solo actor run id for an `inline_background` workflow, or `null`.
pub fn inline_solo_actor(scheduler: *const Scheduler, workflow_id: []const u8) ?[]const u8 {
    for (scheduler.inline_solo_actors.items) |item| {
        if (std.mem.eql(u8, item.workflow_id, workflow_id)) return item.solo_id;
    }
    return null;
}

fn is_inline_solo_actor(
    scheduler: *const Scheduler,
    workflow_id: []const u8,
    caller_id: []const u8,
) bool {
    const solo = scheduler.inline_solo_actor(workflow_id) orelse return false;
    return std.mem.eql(u8, solo, caller_id);
}

fn active_inline_plan_step(scheduler: *const Scheduler, workflow_id: []const u8) u32 {
    for (scheduler.inline_stages.items) |*item| {
        if (std.mem.eql(u8, item.workflow_id, workflow_id)) return item.plan_step;
    }
    return 0;
}

fn set_inline_stage(
    scheduler: *Scheduler,
    workflow_id: []const u8,
    stage: workflow_runtime.InlineStage,
    plan_step: u32,
) error{OutOfMemory}!void {
    const gpa = scheduler.gpa;
    const cloned = try clone_inline_stage(gpa, stage);
    for (scheduler.inline_stages.items) |*item| {
        if (std.mem.eql(u8, item.workflow_id, workflow_id)) {
            item.stage.deinit(gpa);
            item.stage = cloned;
            item.plan_step = plan_step;
            return;
        }
    }
    var owned_stage = cloned;
    errdefer owned_stage.deinit(gpa);
    const owned_wf = try gpa.dupe(u8, workflow_id);
    errdefer gpa.free(owned_wf);
    try scheduler.inline_stages.append(gpa, .{
        .workflow_id = owned_wf,
        .stage = owned_stage,
        .plan_step = plan_step,
    });
}

fn open_planner_rw(arena: std.mem.Allocator, root: []const u8) ?Db {
    if (root.len == 0) return null;
    const file = std.fs.path.join(arena, &.{ root, "planner.db" }) catch return null;
    const path = arena.dupeSentinel(u8, file, 0) catch return null;
    var refusal: store.Refusal = .{};
    return store.open(.planner, path, .read_write, &refusal) catch |err| {
        std.log.warn("subagents: planner.db did not open read-write: {t}", .{err});
        return null;
    };
}

fn workflow_session(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    parent: []const u8,
) []const u8 {
    if (std.mem.startsWith(u8, parent, actor_module.SESSION_PREFIX))
        return parent[actor_module.SESSION_PREFIX.len..];
    if (scheduler.actor.find(parent)) |pi| {
        const s = scheduler.actor.session_of(pi);
        if (s.len > 0) return s;
    }
    if (parent.len == 0) return "";
    return (db_module.run_session(scheduler.db, arena, parent) catch null) orelse "";
}

fn create_workflow_plan(scheduler: *Scheduler, arena: std.mem.Allocator, run: *const Run) i64 {
    if (scheduler.options.state_root.len == 0 or run.workflow_code.len == 0) return 0;
    const session = scheduler.workflow_session(arena, run.parent);
    if (session.len == 0) return 0;
    const stages = workflow_runtime.extract_stages(
        scheduler.gpa,
        arena,
        run.workflow_code,
    ) catch return 0;
    if (stages.len == 0) return 0;
    var pdb = open_planner_rw(arena, scheduler.options.state_root) orelse return 0;
    defer pdb.close();
    const steps = arena.alloc(planner.StepIn, stages.len) catch return 0;
    for (stages, steps) |stage, *out| out.* = .{ .title = stage.title, .kind = stage.kind };
    const title = if (run.workflow_name.len > 0)
        run.workflow_name
    else if (run.name.len > 0)
        run.name
    else
        "workflow";
    const cwd = if (run.cwd.len > 0) run.cwd else scheduler.options.project_root;
    const now_ms = scheduler.clock.wall_ms();
    const created = planner.create(pdb, cwd, session, title, "", steps, now_ms) catch |err| {
        std.log.warn("subagents: workflow plan create for {s} failed: {t}", .{ run.id, err });
        return 0;
    };
    return switch (created) {
        .ok => |id| id,
        .refused => 0,
    };
}

fn drop_workflow_plan(scheduler: *Scheduler, arena: std.mem.Allocator, plan_id: i64) void {
    var pdb = open_planner_rw(arena, scheduler.options.state_root) orelse return;
    defer pdb.close();
    _ = planner.drop(pdb, plan_id) catch |err| {
        std.log.warn("subagents: workflow plan {d} cleanup failed: {t}", .{ plan_id, err });
        return;
    };
}

fn pick_workflow_stage_step(
    scheduler: *Scheduler,
    plan_id: i64,
    stage_index: u32,
    kind: run_module.TaskKind,
) u32 {
    if (plan_id == 0 or scheduler.options.state_root.len == 0) return 0;
    var scratch: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer scratch.deinit();
    var pdb = open_planner_rw(scratch.allocator(), scheduler.options.state_root) orelse return 0;
    defer pdb.close();
    const loaded = (planner.load(pdb, scratch.allocator(), plan_id) catch return 0) orelse return 0;
    return planner.pick_stage_step(&loaded, stage_index, kind);
}

fn close_workflow_step(
    scheduler: *Scheduler,
    plan_id: i64,
    step_hint: u32,
    kind: run_module.TaskKind,
    state: planner.StepState,
    checker: []const u8,
    note: []const u8,
    now_ms: i64,
) void {
    if (plan_id == 0 or scheduler.options.state_root.len == 0) return;
    var scratch: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var pdb = open_planner_rw(arena, scheduler.options.state_root) orelse return;
    defer pdb.close();
    const step_n = if (step_hint != 0) step_hint else blk: {
        const loaded = (planner.load(pdb, arena, plan_id) catch return) orelse return;
        break :blk planner.pick_stage_step(&loaded, 0, kind);
    };
    if (step_n == 0) return;
    _ = planner.close_step(pdb, arena, plan_id, step_n, state, checker, note, now_ms) catch |err| {
        std.log.warn(
            "subagents: workflow step {d} of plan {d} failed: {t}",
            .{ step_n, plan_id, err },
        );
        return;
    };
}

fn close_ended_plan_steps(scheduler: *Scheduler, index: u32) void {
    if (scheduler.options.state_root.len == 0) return;
    const run = scheduler.actor.get(index);
    if (run.plan == 0) return;
    const now_ms = scheduler.clock.wall_ms();
    var scratch: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var pdb = open_planner_rw(arena, scheduler.options.state_root) orelse return;
    defer pdb.close();
    if (run.role == .workflow) {
        const loaded = (planner.load(pdb, arena, run.plan) catch return) orelse return;
        if (loaded.state != .open) return;
        for (loaded.steps) |step| {
            if (planner.ended(step.state)) continue;
            if (step.who.len > 0) if (scheduler.actor.find(step.who)) |oi|
                if (scheduler.actor.get(oi).state.live()) continue;
            _ = planner.close_step(
                pdb,
                arena,
                run.plan,
                step.n,
                .skipped,
                run.id,
                "workflow ended",
                now_ms,
            ) catch |err| {
                std.log.warn(
                    "subagents: workflow end close step {d} of plan {d}: {t}",
                    .{ step.n, run.plan, err },
                );
            };
        }
        return;
    }
    if (run.step == 0) return;
    const parent_is_wf = if (scheduler.actor.find(run.parent)) |pi|
        scheduler.actor.get(pi).role == .workflow
    else
        false;
    if (!parent_is_wf) return;
    const st: planner.StepState = if (run.state == .done) .done else .skipped;
    _ = planner.close_step(
        pdb,
        arena,
        run.plan,
        run.step,
        st,
        run.id,
        "workflow stage ended",
        now_ms,
    ) catch |err| {
        std.log.warn(
            "subagents: child end close step {d} of plan {d}: {t}",
            .{ run.step, run.plan, err },
        );
    };
}

fn clear_inline_stage(scheduler: *Scheduler, workflow_id: []const u8) void {
    for (scheduler.inline_stages.items, 0..) |*item, i| {
        if (std.mem.eql(u8, item.workflow_id, workflow_id)) {
            item.deinit(scheduler.gpa);
            _ = scheduler.inline_stages.swapRemove(i);
            return;
        }
    }
}

fn clear_inline_solo_actor(scheduler: *Scheduler, workflow_id: []const u8) void {
    for (scheduler.inline_solo_actors.items, 0..) |*item, i| {
        if (std.mem.eql(u8, item.workflow_id, workflow_id)) {
            item.deinit(scheduler.gpa);
            _ = scheduler.inline_solo_actors.swapRemove(i);
            return;
        }
    }
}

fn format_inline_stage_prompt(
    gpa: std.mem.Allocator,
    workflow_id: []const u8,
    stage: workflow_runtime.InlineStage,
) error{OutOfMemory}![]u8 {
    return gpa.print(
        coord_prompts.INLINE_STAGE_PROMPT_FMT,
        .{ workflow_id, stage.step_seq, stage.kind, stage.task },
    );
}

fn dispatch_inline_background_stage(
    scheduler: *Scheduler,
    wf_index: u32,
    workflow_id: []const u8,
    stage: workflow_runtime.InlineStage,
) Error!void {
    const gpa = scheduler.gpa;
    const prompt = try format_inline_stage_prompt(gpa, workflow_id, stage);
    defer gpa.free(prompt);

    if (scheduler.inline_solo_actor(workflow_id)) |existing_solo| {
        const solo_id = try gpa.dupe(u8, existing_solo);
        defer gpa.free(solo_id);
        _ = try db_module.mail_send(scheduler.db, .{
            .event_kind = .message,
            .sender = workflow_id,
            .recipient = solo_id,
            .text = prompt,
        }, scheduler.clock.wall_ms());
        if (scheduler.options.ring) |r| r.ring(solo_id);
        if (scheduler.actor.find(solo_id)) |solo_idx| {
            try scheduler.send(.{ .mail = .{
                .run = solo_idx,
                .sender = workflow_id,
                .reply_to = 0,
            } });
        }
        return;
    }

    const wf = scheduler.actor.get(wf_index);
    var solo_id_buf: [19]u8 = undefined;
    const hash = std.hash.Wyhash.hash(0x5010_b4c0, workflow_id);
    const solo_id = std.fmt.bufPrint(&solo_id_buf, "yw_{x:0>16}", .{hash}) catch unreachable;

    var solo_run: Run = .{
        .role = .subagent,
        .worktree = wf.worktree,
    };
    errdefer solo_run.deinit(gpa);
    try solo_run.set(gpa, "id", solo_id);
    try solo_run.set(gpa, "parent", workflow_id);
    try solo_run.set(gpa, "task", prompt);
    const solo_name = if (wf.workflow_name.len > 0) wf.workflow_name else "inline-solo";
    try solo_run.set(gpa, "name", solo_name);
    try solo_run.set(gpa, "cwd", wf.cwd);
    try solo_run.set(gpa, "policy", wf.policy);
    try solo_run.set(gpa, "skills", wf.skills);
    try solo_run.set(gpa, "model", wf.model);

    const wf_id_copy = try gpa.dupe(u8, workflow_id);
    errdefer gpa.free(wf_id_copy);
    const solo_id_copy = try gpa.dupe(u8, solo_id);
    errdefer gpa.free(solo_id_copy);
    try scheduler.inline_solo_actors.ensureUnusedCapacity(gpa, 1);

    _ = try scheduler.start(solo_run);
    scheduler.inline_solo_actors.appendAssumeCapacity(.{
        .workflow_id = wf_id_copy,
        .solo_id = solo_id_copy,
    });
}

/// Delivers the result of an open inline workflow stage and deterministically advances the
/// workflow to its next stage, wait, or terminal state.
pub fn deliver_inline_stage(
    scheduler: *Scheduler,
    workflow_id: []const u8,
    caller_id: []const u8,
    verb: run_module.TaskKind,
    outcome: workflow_journal.Outcome,
    now_ms: i64,
) InlineDeliverError!InlineDeliverResult {
    const wf_idx = scheduler.actor.find(workflow_id) orelse return error.NotFound;
    const wf = scheduler.actor.get(wf_idx);
    if (wf.role != .workflow) return error.NotFound;
    if (!wf.state.live()) return error.WorkflowNotLive;

    const is_owner = std.mem.eql(u8, wf.parent, caller_id) or
        std.mem.eql(u8, wf.id, caller_id) or
        (wf.exec_mode == .inline_background and
            scheduler.is_inline_solo_actor(wf.id, caller_id));
    if (!is_owner) return error.NotOwner;

    const seq = wf.inline_stage_seq orelse return error.NoOpenStage;
    const expected_verb = wf.inline_stage_verb orelse return error.NoOpenStage;
    if (verb != expected_verb) return error.VerbMismatch;
    const wf_plan = wf.plan;
    const plan_step = scheduler.active_inline_plan_step(workflow_id);

    try workflow_runtime.deliver_inline_stage(
        scheduler.db,
        scheduler.gpa,
        workflow_id,
        seq,
        outcome,
        now_ms,
    );

    const wf_mut = scheduler.actor.get(wf_idx);
    wf_mut.inline_stage_seq = null;
    wf_mut.inline_stage_verb = null;
    try wf_mut.set(scheduler.gpa, "inline_stage_key", "");
    scheduler.clear_inline_stage(workflow_id);
    try scheduler.persist(wf_idx);
    if (wf_plan != 0) {
        scheduler.close_workflow_step(
            wf_plan,
            plan_step,
            expected_verb,
            .done,
            caller_id,
            "deliver{} stage ended",
            now_ms,
        );
    }

    try scheduler.send(.{ .@"resume" = .{ .run = wf_idx, .text = "" } });

    const after = scheduler.actor.get(wf_idx);
    switch (after.state) {
        .done => return .{ .done = try scheduler.gpa.dupe(u8, after.result) },
        .failed, .cancelled, .died => return .{
            .failed = try scheduler.gpa.dupe(u8, after.@"error"),
        },
        .sleeping, .queued, .running => {
            if (after.inline_stage_seq != null) {
                if (scheduler.active_inline_stage(workflow_id)) |st| {
                    return .{ .stage = try clone_inline_stage(scheduler.gpa, st.*) };
                }
            }
            return .waiting;
        },
    }
}

/// Runs one replay turn of a workflow run in the host process and feeds `.turn_ended` back.
fn parse_route_entries(
    arena: std.mem.Allocator,
    items: []const std.json.Value,
) error{ OutOfMemory, InvalidNativeArgs }![]const strategy_module.RouteEntry {
    if (items.len == 0) return &.{};
    const out = try arena.alloc(strategy_module.RouteEntry, items.len);
    for (items, out) |item, *slot| {
        switch (item) {
            .string => |raw| {
                const parsed = strategy_module.RouteEntry.parse(raw) catch
                    return error.InvalidNativeArgs;
                slot.* = .{
                    .model = try arena.dupe(u8, parsed.model),
                    .effort = parsed.effort,
                };
            },
            .object => |obj| {
                const mv = obj.get("model") orelse return error.InvalidNativeArgs;
                if (mv != .string or mv.string.len == 0) return error.InvalidNativeArgs;
                const ev = obj.get("effort") orelse return error.InvalidNativeArgs;
                if (ev != .string) return error.InvalidNativeArgs;
                const effort = std.meta.stringToEnum(strategy_module.Effort, ev.string) orelse
                    return error.InvalidNativeArgs;
                slot.* = .{
                    .model = try arena.dupe(u8, mv.string),
                    .effort = effort,
                };
            },
            else => return error.InvalidNativeArgs,
        }
    }
    return out;
}

fn parse_string_list(
    arena: std.mem.Allocator,
    val: std.json.Value,
) error{ OutOfMemory, InvalidNativeArgs }![]const []const u8 {
    if (val != .array) return error.InvalidNativeArgs;
    if (val.array.items.len == 0) return &.{};
    const out = try arena.alloc([]const u8, val.array.items.len);
    for (val.array.items, out) |item, *slot| {
        if (item != .string) return error.InvalidNativeArgs;
        slot.* = item.string;
    }
    return out;
}

fn run_workflow(scheduler: *Scheduler, index: u32) void {
    const gpa = scheduler.gpa;
    const exec_mode = scheduler.actor.get(index).exec_mode;
    const wf_depth = scheduler.actor.get(index).workflow_depth;
    const owner = gpa.dupe(u8, scheduler.actor.get(index).id) catch return;
    defer gpa.free(owner);
    const parent = gpa.dupe(u8, scheduler.actor.get(index).parent) catch return;
    defer gpa.free(parent);
    const session = gpa.dupe(u8, scheduler.actor.session_of(index)) catch return;
    defer gpa.free(session);
    const code = gpa.dupe(u8, scheduler.actor.get(index).workflow_code) catch return;
    defer gpa.free(code);
    const args_json = gpa.dupe(u8, scheduler.actor.get(index).workflow_args) catch return;
    defer gpa.free(args_json);
    const cwd = gpa.dupe(u8, scheduler.actor.get(index).cwd) catch return;
    defer gpa.free(cwd);
    const policy = gpa.dupe(u8, scheduler.actor.get(index).policy) catch return;
    defer gpa.free(policy);
    const skills = gpa.dupe(u8, scheduler.actor.get(index).skills) catch return;
    defer gpa.free(skills);
    const model = gpa.dupe(u8, scheduler.actor.get(index).model) catch return;
    defer gpa.free(model);
    const run_task = gpa.dupe(u8, scheduler.actor.get(index).task) catch return;
    defer gpa.free(run_task);
    const plan_id = scheduler.actor.get(index).plan;

    const Ctx = struct {
        scheduler: *Scheduler,
        owner: []const u8,
        parent: []const u8,
        session: []const u8,
        cwd: []const u8,
        policy: []const u8,
        skills: []const u8,
        model: []const u8,
        plan_id: i64,
        home: []const u8 = "",
        pending_base_branch: []const u8 = "",
        prompts_arena: std.heap.ArenaAllocator,
        cached_prompts: ?prompt_files.Outcome(prompt_files.Loaded) = null,

        const MapError = Error || branch_ledger.Error || handoff_module.CollectError;

        /// The prompt overrides of this workflow run: prefers the session's pinned overrides in
        /// `session.db`, falls back to disk once, and caches the result for later stages.
        fn prompt_overrides(
            self: *@This(),
            io: std.Io,
        ) workflow_runtime.CallbackError!prompt_files.Outcome(prompt_files.Loaded) {
            if (self.cached_prompts) |cached| return cached;
            const cache_arena = self.prompts_arena.allocator();
            const options = &self.scheduler.options;
            const root = if (options.project_root.len > 0) options.project_root else self.cwd;
            if (self.session.len > 0 and root.len > 0) {
                const db_path: ?[:0]u8 = session_module.db_path(
                    cache_arena,
                    root,
                    self.session,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (db_path) |path| {
                    switch (try prompt_files.PromptPin.read(cache_arena, io, path)) {
                        .kept => |overrides| {
                            const res: prompt_files.Outcome(prompt_files.Loaded) = .{
                                .ok = .{ .overrides = overrides },
                            };
                            self.cached_prompts = res;
                            return res;
                        },
                        .none, .unread => {},
                    }
                }
            }
            if (options.state_root.len == 0) {
                const res: prompt_files.Outcome(prompt_files.Loaded) = .{
                    .ok = .{ .overrides = &.{} },
                };
                self.cached_prompts = res;
                return res;
            }
            const res = try prompt_files.load(cache_arena, io, .{
                .root = root,
                .home = self.home,
                .store_path = try std.fs.path.join(
                    cache_arena,
                    &.{ options.state_root, plugin_consent.STORE_FILE },
                ),
            });
            self.cached_prompts = res;
            return res;
        }
        fn map_err(err: MapError) workflow_runtime.CallbackError {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
        }

        fn direct_request(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            req: requests_module.Request,
        ) Coordinator.RequestError!requests_module.Reply {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (req.kind != .start) return .{ .ok = false, .@"error" = "unsupported request" };
            const run = req.run orelse return .{ .ok = false, .@"error" = "start needs a run" };
            if (run.id.len == 0) return .{ .ok = false, .@"error" = "start needs a run id" };
            if (self.scheduler.actor.find(run.id)) |ci| {
                const existing = self.scheduler.actor.get(ci);
                if (!std.mem.eql(u8, existing.parent, self.owner)) {
                    return .{ .ok = false, .@"error" = "run id belongs to another parent" };
                }
                return .{ .ok = true, .id = run.id };
            }
            if (try db_module.run_get(self.scheduler.db, self.scheduler.gpa, run.id)) |found| {
                var r = found;
                defer r.deinit(self.scheduler.gpa);
                if (!std.mem.eql(u8, r.parent, self.owner)) {
                    return .{ .ok = false, .@"error" = "run id belongs to another parent" };
                }
                return .{ .ok = true, .id = run.id };
            }
            var owned = try run.clone(self.scheduler.gpa);
            if (owned.worktree and self.pending_base_branch.len > 0) {
                owned.set(
                    self.scheduler.gpa,
                    "worktree_base",
                    self.pending_base_branch,
                ) catch |err| {
                    owned.deinit(self.scheduler.gpa);
                    return err;
                };
            }
            _ = self.scheduler.start(owned) catch |err| switch (err) {
                error.LimitRefused => return .{
                    .ok = false,
                    .@"error" = try arena.dupe(u8, self.scheduler.refused()),
                },
                else => |e| return e,
            };
            return .{ .ok = true, .id = run.id };
        }

        fn workflow_model(
            raw: *anyopaque,
            arena: std.mem.Allocator,
        ) std.mem.Allocator.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return arena.dupe(u8, self.model);
        }

        const REQUEST_NEEDS_PLANNER = "subagent start: request needs planner.db, which the " ++
            "host of this workflow did not open; start the lane without request";

        /// True when the start arguments of a child hold the `request` field.
        fn names_request(
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) std.mem.Allocator.Error!bool {
            const parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                input_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            return parsed == .object and parsed.object.contains("request");
        }

        /// The coordinator that starts this workflow's children.
        fn coordinator_of(
            self: *@This(),
            arena: std.mem.Allocator,
        ) std.mem.Allocator.Error!Coordinator {
            const options = &self.scheduler.options;
            return .{
                .db = self.scheduler.db,
                .planner_db = self.scheduler.db,
                .root = options.project_root,
                .global_settings = if (options.state_root.len > 0)
                    try std.fs.path.join(arena, &.{ options.state_root, "settings.json" })
                else
                    null,
                .io = options.io,
                .control = .{
                    .context = self,
                    .request_fn = direct_request,
                    .start_model_fn = workflow_model,
                },
                .clock = self.scheduler.clock,
                .caller = .{
                    .id = self.owner,
                    .session = self.session,
                    .cwd = self.cwd,
                    .policy = self.policy,
                    .skills = self.skills,
                    .role = .workflow,
                },
                .seed = 0,
            };
        }

        /// Why the chain stops the one agent that serves the stages of an inline workflow.
        fn solo_refusal(
            self: *@This(),
            arena: std.mem.Allocator,
            worktree: bool,
        ) std.mem.Allocator.Error!?[]const u8 {
            const coord = try self.coordinator_of(arena);
            return coord.chain_spawn_refusal(arena, .subagent, self.model, worktree);
        }

        fn start_child(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            spec: workflow_runtime.ChildSpec,
        ) workflow_runtime.CallbackError!workflow_runtime.StartResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // Idempotent: if the deterministic request_run_id already exists, return it.
            if (self.scheduler.actor.find(spec.id)) |ci| {
                const existing = self.scheduler.actor.get(ci);
                if (!std.mem.eql(u8, existing.parent, self.owner)) {
                    return .{ .refused = "run id belongs to another parent" };
                }
                return .{ .ok = try arena.dupe(u8, spec.id) };
            }
            const persisted = db_module.run_get(
                self.scheduler.db,
                self.scheduler.gpa,
                spec.id,
            ) catch |e| return map_err(e);
            if (persisted) |found| {
                var r = found;
                defer r.deinit(self.scheduler.gpa);
                if (!std.mem.eql(u8, r.parent, self.owner)) {
                    return .{ .refused = "run id belongs to another parent" };
                }
                return .{ .ok = try arena.dupe(u8, spec.id) };
            }
            const rework_id = std.mem.trim(u8, spec.rework, " \t\r\n");
            if (rework_id.len > 0) {
                const resumed = self.scheduler.resume_for_rework(
                    self.owner,
                    rework_id,
                    spec.task,
                ) catch |e| return map_err(e);
                if (resumed) {
                    branch_ledger.clear_verdict(self.scheduler.db, rework_id) catch |e|
                        return map_err(e);
                    return .{ .ok = try arena.dupe(u8, rework_id) };
                }
            }
            // The request and plan rows live in planner.db, which the scheduler opens on demand.
            var ledger: ?commitments.Ledger = null;
            defer if (ledger) |*open| open.close();
            if (try names_request(arena, spec.args_json)) {
                ledger = try commitments.Ledger.open(
                    arena,
                    self.scheduler.options.io orelse std.Io.Threaded.global_single_threaded.io(),
                    self.scheduler.options.state_root,
                    self.scheduler.options.project_root,
                ) orelse return .{ .refused = REQUEST_NEEDS_PLANNER };
            }
            var wf_planner: ?Db = null;
            defer if (wf_planner) |*open| open.close();
            if (ledger == null and self.plan_id != 0) {
                wf_planner = open_planner_rw(arena, self.scheduler.options.state_root);
            }
            const planner_handle: ?Db = if (ledger) |open|
                open.planner_db
            else
                wf_planner;
            const stage_step: u32 = if (self.plan_id != 0) blk: {
                const pdb = planner_handle orelse break :blk 0;
                const loaded = (planner.load(pdb, arena, self.plan_id) catch break :blk 0) orelse
                    break :blk 0;
                break :blk planner.pick_stage_step(&loaded, spec.stage_index, spec.kind);
            } else 0;
            var coord = try self.coordinator_of(arena);
            if (planner_handle) |open| coord.planner_db = open;
            if (ledger) |open| coord.backlog_project = open.project;
            if (stage_step != 0) coord.caller.plan = self.plan_id;
            var effective_spec = spec;
            const from_id = std.mem.trim(u8, effective_spec.from, " \t\r\n");
            if (from_id.len > 0) {
                const handoff_res = try self.collect_handoff(arena, from_id);
                if (handoff_res.failed) return .{ .refused = handoff_res.text };
                if (handoff_res.text.len > 0) {
                    effective_spec.handoff = if (effective_spec.handoff.len > 0)
                        try std.fmt.allocPrint(
                            arena,
                            "{s}\n\n{s}",
                            .{ handoff_res.text, effective_spec.handoff },
                        )
                    else
                        handoff_res.text;
                }
                if (effective_spec.base_branch.len == 0 and effective_spec.worktree) {
                    const prior_branch = try self.prior_run_branch(arena, from_id);
                    if (prior_branch.len > 0) {
                        effective_spec.base_branch = prior_branch;
                    }
                }
            }
            if (rework_id.len > 0 and effective_spec.worktree and
                effective_spec.base_branch.len == 0)
            {
                const prior_branch = try self.prior_run_branch(arena, rework_id);
                if (prior_branch.len > 0) {
                    effective_spec.base_branch = prior_branch;
                    effective_spec.task = try arena.print(
                        REWORK_ON_BRANCH,
                        .{ prior_branch, rework_id, effective_spec.task },
                    );
                }
            } else if (rework_id.len > 0 and !effective_spec.worktree) {
                effective_spec.task = try arena.print(
                    REWORK_IN_FOLDER,
                    .{ rework_id, effective_spec.task },
                );
            }
            {
                const io = self.scheduler.options.io orelse
                    std.Io.Threaded.global_single_threaded.io();
                const has_stage_override = effective_spec.specialization.len > 0 or
                    effective_spec.instructions.len > 0 or
                    effective_spec.commands.len > 0 or
                    effective_spec.skills.len > 0;
                const prompts = switch (try self.prompt_overrides(io)) {
                    .ok => |loaded| loaded.overrides,
                    .refused => |why| return .{ .refused = why },
                };
                const spec_res = workflow_specializations.resolve(
                    arena,
                    io,
                    self.cwd,
                    self.home,
                    effective_spec.kind,
                    .{
                        .specialization = effective_spec.specialization,
                        .instructions = effective_spec.instructions,
                        .prompt_mode = effective_spec.prompt_mode,
                        .commands = effective_spec.commands,
                        .skills = effective_spec.skills,
                        .texts = prompts,
                    },
                ) catch |err| return map_err(err);
                switch (spec_res) {
                    .refused => |why| return .{ .refused = why },
                    .ok => |resolved| {
                        if (effective_spec.model.len == 0 and resolved.model.len > 0) {
                            effective_spec.model = resolved.model;
                        }
                        if (effective_spec.effort == null and resolved.effort != null) {
                            effective_spec.effort = resolved.effort;
                        }
                        if ((has_stage_override or resolved.prompt_block.len > 0) and
                            !workflow_specializations.has_block(effective_spec.task))
                        {
                            effective_spec.task = try std.fmt.allocPrint(
                                arena,
                                "{s}\n\n{s}",
                                .{ resolved.prompt_block, effective_spec.task },
                            );
                        }
                    },
                }
            }
            const child_args = try normalize_child_args(arena, effective_spec);
            self.pending_base_branch = effective_spec.base_branch;
            defer self.pending_base_branch = "";
            const res = try coord.start_child_json(
                arena,
                child_args,
                effective_spec.request_id,
                stage_step,
            );
            if (res.failed) return .{ .refused = res.text };
            return .{ .ok = try arena.dupe(u8, effective_spec.id) };
        }

        fn collect_handoff(
            self: *const @This(),
            arena: std.mem.Allocator,
            of: []const u8,
        ) workflow_runtime.CallbackError!handoff_module.Result {
            var planner_db: ?Db = null;
            defer if (planner_db) |*db| db.close();
            if (self.scheduler.options.state_root.len > 0) {
                planner_db = open_planner_for_limits(arena, self.scheduler.options.state_root);
            }
            const caller: Coordinator.Caller = .{
                .id = self.owner,
                .session = self.parent,
                .cwd = self.cwd,
                .policy = self.policy,
                .skills = self.skills,
                .role = .workflow,
            };
            const place: handoff_module.Place = .{
                .project = self.scheduler.db,
                .planner = planner_db,
                .caller = caller,
                .io = self.scheduler.options.io,
                .query = .{
                    .project = self.scheduler.db,
                    .planner = planner_db orelse self.scheduler.db,
                    .session = "",
                    .caller = caller,
                    .io = self.scheduler.options.io,
                    .root = self.cwd,
                },
            };
            return handoff_module.run(place, arena, .{ .of = of }) catch |e|
                return map_err(e);
        }

        fn prior_run_branch(
            self: *const @This(),
            arena: std.mem.Allocator,
            run_id: []const u8,
        ) workflow_runtime.CallbackError![]const u8 {
            if (self.scheduler.actor.find(run_id)) |ci| {
                const r = self.scheduler.actor.get(ci);
                if (r.wt_branch.len > 0) return arena.dupe(u8, r.wt_branch);
            } else {
                const persisted = db_module.run_get(
                    self.scheduler.db,
                    self.scheduler.gpa,
                    run_id,
                ) catch |e| return map_err(e);
                if (persisted) |found| {
                    var r = found;
                    defer r.deinit(self.scheduler.gpa);
                    if (r.wt_branch.len > 0) return arena.dupe(u8, r.wt_branch);
                }
            }
            const ledger_row = branch_ledger.get(
                self.scheduler.db,
                arena,
                run_id,
            ) catch |e| return map_err(e);
            if (ledger_row) |row| {
                if (row.branch.len > 0) return row.branch;
            }
            return "";
        }
        fn normalize_child_args(
            arena: std.mem.Allocator,
            spec: workflow_runtime.ChildSpec,
        ) std.mem.Allocator.Error![]const u8 {
            var obj: std.json.ObjectMap = .empty;
            if (spec.args_json.len > 0) {
                const parsed = std.json.parseFromSliceLeaky(
                    std.json.Value,
                    arena,
                    spec.args_json,
                    .{},
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => std.json.Value.null,
                };
                if (parsed == .object) obj = parsed.object;
            }
            if (spec.task.len > 0) {
                try obj.put(arena, "task", .{ .string = spec.task });
            }
            if (spec.handoff.len > 0) {
                const current_task: []const u8 = if (obj.get("task")) |v| switch (v) {
                    .string => |s| s,
                    else => "",
                } else "";
                const merged_task = if (current_task.len > 0)
                    try std.fmt.allocPrint(
                        arena,
                        "{s}\n\nHandoff:\n{s}",
                        .{ current_task, spec.handoff },
                    )
                else
                    spec.handoff;
                try obj.put(arena, "task", .{ .string = merged_task });
            }
            if (!obj.contains("kind")) {
                try obj.put(arena, "kind", .{ .string = @tagName(spec.kind) });
            }
            if (spec.name.len > 0 and !obj.contains("name")) {
                try obj.put(arena, "name", .{ .string = spec.name });
            }
            if (spec.model.len > 0) {
                try obj.put(arena, "model", .{ .string = spec.model });
            } else if (obj.get("model")) |v| {
                if (v == .string and v.string.len == 0) _ = obj.swapRemove("model");
            }
            if (spec.effort) |eff| {
                try obj.put(arena, "effort", .{ .string = @tagName(eff) });
            } else if (obj.get("effort")) |v| {
                if (v == .string and v.string.len == 0) _ = obj.swapRemove("effort");
            }
            if (!obj.contains("worktree")) {
                try obj.put(arena, "worktree", .{ .bool = spec.worktree });
            }
            if (spec.group.len > 0 and !obj.contains("group")) {
                try obj.put(arena, "group", .{ .string = spec.group });
            } else if (obj.get("group")) |v| {
                if (v == .string and v.string.len == 0) _ = obj.swapRemove("group");
            }
            if (obj.get("of")) |v| {
                if (v == .string and v.string.len == 0) _ = obj.swapRemove("of");
            }
            _ = obj.swapRemove("handoff");
            _ = obj.swapRemove("base_branch");
            _ = obj.swapRemove("from");
            _ = obj.swapRemove("rework");
            _ = obj.swapRemove("target");
            _ = obj.swapRemove("specialization");
            _ = obj.swapRemove("instructions");
            _ = obj.swapRemove("prompt_mode");
            _ = obj.swapRemove("commands");
            _ = obj.swapRemove("skills");
            const has_query = if (obj.get("query")) |v| v != .null else false;
            const has_query_skip = if (obj.get("query_skip")) |v|
                v == .string and std.mem.trim(u8, v.string, " \t\r\n").len > 0
            else
                false;
            if (!has_query and !has_query_skip) {
                try obj.put(arena, "query_skip", .{
                    .string = if (spec.handoff.len > 0) "workflow handoff" else "workflow",
                });
            }
            return std.json.Stringify.valueAlloc(
                arena,
                std.json.Value{ .object = obj },
                .{},
            );
        }

        fn build_child_status(
            self: *const @This(),
            arena: std.mem.Allocator,
            r: *const run_module.Run,
        ) workflow_runtime.CallbackError!workflow_runtime.ChildStatus {
            const ledger_row = branch_ledger.get(
                self.scheduler.db,
                arena,
                r.id,
            ) catch |e| return map_err(e);
            const ledger_branch = if (ledger_row) |row| row.branch else "";
            const ledger_tip = if (ledger_row) |row| row.tip else "";
            const ledger_verdict = if (ledger_row) |row| row.verdict else null;

            const branch_src = if (r.wt_branch.len > 0) r.wt_branch else ledger_branch;
            const head_src = if (ledger_tip.len > 0) ledger_tip else r.wt_tip;

            const verdict: ?branch_ledger.Verdict = if (ledger_verdict) |v|
                v
            else blk: {
                if (branch_ledger.latest_lane_by(
                    self.scheduler.db,
                    arena,
                    r.id,
                ) catch |e| return map_err(e)) |lane| {
                    if (branch_ledger.latest_verdict_by(
                        self.scheduler.db,
                        lane,
                        r.id,
                    ) catch |e| return map_err(e)) |v| break :blk v;
                }
                if (r.kind == .review or r.role == .reviewer) {
                    const details = review_done_details(self.scheduler.db, arena, r) catch |e|
                        return map_err(e);
                    if (details.verdict) |v| break :blk v;
                    if (self.scheduler.options.state_root.len > 0) {
                        if (open_planner_for_limits(
                            arena,
                            self.scheduler.options.state_root,
                        )) |opened| {
                            var planner_db = opened;
                            defer planner_db.close();
                            const planned = planner.review_verdict(planner_db, r.id) catch |err| v: {
                                std.log.warn(
                                    "subagents: the verdict of {s} was not read: {t}",
                                    .{ r.id, err },
                                );
                                break :v planner.Verdict.none;
                            };
                            break :blk switch (planned) {
                                .approve => .approve,
                                .changes => .changes,
                                .none => null,
                            };
                        }
                    }
                }
                break :blk null;
            };

            const stored_answer: []const u8 = if (self.scheduler.actor.find(r.id)) |ci|
                (self.scheduler.answer_read(arena, ci) catch |e| return map_err(e)) orelse ""
            else
                (db_module.run_answer(self.scheduler.db, arena, r.id) catch |e|
                    return map_err(e)) orelse "";
            const result_copy = try arena.dupe(u8, r.result);

            return .{
                .id = try arena.dupe(u8, r.id),
                .state = r.state,
                .result = result_copy,
                .@"error" = try arena.dupe(u8, r.@"error"),
                .status = r.report,
                .branch = try arena.dupe(u8, branch_src),
                .head = try arena.dupe(u8, head_src),
                .verdict = verdict,
                .end_cause = r.cause,
                .answer = if (stored_answer.len > 0) stored_answer else result_copy,
                .drift = r.drift,
                .drift_level = r.drift_level,
                .turn_count = r.turns,
            };
        }

        fn lookup_child(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            id: []const u8,
        ) workflow_runtime.CallbackError!?workflow_runtime.ChildStatus {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.scheduler.actor.find(id)) |ci| {
                const r = self.scheduler.actor.get(ci);
                if (!std.mem.eql(u8, r.parent, self.owner)) return null;
                return try self.build_child_status(arena, r);
            }
            const loaded = db_module.run_get(
                self.scheduler.db,
                self.scheduler.gpa,
                id,
            ) catch |e| return map_err(e);
            if (loaded) |found| {
                var r = found;
                defer r.deinit(self.scheduler.gpa);
                if (!std.mem.eql(u8, r.parent, self.owner)) return null;
                return try self.build_child_status(arena, &r);
            }
            return null;
        }

        fn list_children(
            raw: *anyopaque,
            arena: std.mem.Allocator,
        ) workflow_runtime.CallbackError![]const workflow_runtime.ChildStatus {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var list: std.ArrayList(workflow_runtime.ChildStatus) = .empty;
            for (self.scheduler.actor.entries.items) |entry| {
                if (!std.mem.eql(u8, entry.run.parent, self.owner)) continue;
                try list.append(arena, try self.build_child_status(arena, &entry.run));
            }
            const persisted = db_module.run_load_children(
                self.scheduler.db,
                self.scheduler.gpa,
                self.owner,
            ) catch |e| return map_err(e);
            defer {
                for (persisted) |*r| r.deinit(self.scheduler.gpa);
                self.scheduler.gpa.free(persisted);
            }
            for (persisted) |*r| {
                if (self.scheduler.actor.find(r.id) != null) continue;
                try list.append(arena, try self.build_child_status(arena, r));
            }
            return list.items;
        }

        fn read_mail(
            raw: *anyopaque,
            arena: std.mem.Allocator,
        ) workflow_runtime.CallbackError![]const workflow_runtime.MailItem {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var stmt = self.scheduler.db.prepare(
                "SELECT id, sender, text, coalesce(kind, ''), coalesce(run, ''), at " ++
                    "FROM mail WHERE recipient = ?1 ORDER BY id ASC LIMIT 256",
            ) catch |e| return map_err(e);
            defer stmt.finalize();
            stmt.bind_text(1, self.owner) catch |e| return map_err(e);
            var list: std.ArrayList(workflow_runtime.MailItem) = .empty;
            while (stmt.step() catch |e| return map_err(e)) {
                try list.append(arena, .{
                    .id = stmt.column_int(0),
                    .sender = try arena.dupe(u8, stmt.column_text(1)),
                    .text = try arena.dupe(u8, stmt.column_text(2)),
                    .kind = try arena.dupe(u8, stmt.column_text(3)),
                    .run = try arena.dupe(u8, stmt.column_text(4)),
                    .at = stmt.column_int(5),
                });
            }
            return list.items;
        }

        fn send_decide(
            raw: *anyopaque,
            _: std.mem.Allocator,
            text: []const u8,
        ) workflow_runtime.CallbackError!i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const recipient = if (self.parent.len > 0) self.parent else cleanup_module.PERSON;
            return db_module.mail_send(self.scheduler.db, .{
                .event_kind = .call,
                .priority = .interrupt,
                .sender = self.owner,
                .recipient = recipient,
                .text = text,
                .call = true,
            }, self.scheduler.clock.wall_ms()) catch |e| return map_err(e);
        }

        fn lookup_reply(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            call_id: i64,
        ) workflow_runtime.CallbackError!?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const ans_id = (db_module.answer_of(self.scheduler.db, call_id) catch |e|
                return map_err(e)) orelse return null;
            var mail = (db_module.mail_get(self.scheduler.db, self.scheduler.gpa, ans_id) catch |e|
                return map_err(e)) orelse return null;
            defer mail.deinit(self.scheduler.gpa);
            db_module.mail_mark(self.scheduler.db, ans_id) catch |e| return map_err(e);
            return try arena.dupe(u8, mail.text);
        }

        fn find_call(
            raw: *anyopaque,
            text: []const u8,
        ) workflow_runtime.CallbackError!?i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var stmt = self.scheduler.db.prepare(
                "SELECT id FROM mail WHERE sender = ?1 AND call = 1 AND text = ?2 " ++
                    "AND NOT EXISTS (SELECT 1 FROM workflow_step " ++
                    "WHERE run = ?1 AND child = CAST(mail.id AS TEXT)) " ++
                    "ORDER BY id DESC LIMIT 1",
            ) catch |e| return map_err(e);
            defer stmt.finalize();
            stmt.bind_text(1, self.owner) catch |e| return map_err(e);
            stmt.bind_text(2, text) catch |e| return map_err(e);
            if (!(stmt.step() catch |e| return map_err(e))) return null;
            return stmt.column_int(0);
        }

        fn current_revision(
            raw: *anyopaque,
            arena: std.mem.Allocator,
        ) workflow_runtime.CallbackError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.scheduler.resolve_workflow_revision(arena, self.cwd);
        }

        const NestedArgs = union(enum) { ok: []const u8, refused: []const u8 };

        /// The args of a nested `.zon` workflow after the checks of its contract.
        fn nested_args(
            self: *@This(),
            arena: std.mem.Allocator,
            spec: workflow_runtime.WorkflowChildSpec,
            zon_source: ?[]const u8,
        ) workflow_runtime.CallbackError!NestedArgs {
            const call = std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                spec.call_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .refused = "workflow.start: the call is not valid JSON" },
            };
            const choice: workflow_contract.Choice =
                if (call == .object) .from(call.object) else .{};
            const known = if (zon_source) |source| try workflow_contract.Contract.parse(
                arena,
                if (spec.name.len > 0) spec.name else std.fs.path.stem(spec.path),
                source,
            ) else null;
            var contract = known orelse return if (choice.is_empty())
                .{ .ok = spec.args_json }
            else
                .{ .refused = "workflow.start: " ++ workflow_contract.LUA_CHOICE_REFUSAL };
            if (spec.name.len == 0) contract.path = spec.path;
            const args: ?std.json.Value = if (spec.args_json.len == 0) null else parsed: {
                break :parsed std.json.parseFromSliceLeaky(
                    std.json.Value,
                    arena,
                    spec.args_json,
                    .{},
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .refused = "workflow.start: args is not valid JSON" },
                };
            };
            const stored = db_module.workflow_models_get(self.scheduler.db, arena) catch |err|
                return map_err(err);
            const available: workflow_contract.Available = .{
                .models = try workflow_contract.stored_models(arena, stored),
                .current = self.model,
            };
            return switch (try contract.admit(arena, .nested, args, choice, available)) {
                .ok => |value| .{ .ok = try std.json.Stringify.valueAlloc(arena, value, .{}) },
                .refused => |why| .{
                    .refused = try arena.print("workflow.start: {s}", .{why}),
                },
            };
        }

        fn start_workflow(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            spec: workflow_runtime.WorkflowChildSpec,
        ) workflow_runtime.CallbackError!workflow_runtime.StartResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var wf_code = spec.code;
            var wf_path = spec.path;
            var zon_source: ?[]const u8 = null;
            if (wf_code.len == 0 and spec.name.len > 0) {
                const io = self.scheduler.options.io orelse
                    std.Io.Threaded.global_single_threaded.io();
                const res = project_workflows.resolve_workflow(
                    arena,
                    io,
                    self.cwd,
                    self.home,
                    spec.name,
                ) catch |err| return map_err(err);
                switch (res) {
                    .project_lua, .user_lua, .bundled => |loaded| {
                        wf_code = loaded.code;
                        wf_path = loaded.path;
                        zon_source = loaded.zon_source;
                    },
                    .not_found => {
                        const msg = try std.fmt.allocPrint(
                            arena,
                            "workflow.start: nested workflow \"{s}\" not found",
                            .{spec.name},
                        );
                        return .{ .refused = msg };
                    },
                    .refused => |ref| return .{ .refused = ref.detail },
                }
            } else if (wf_code.len == 0 and spec.path.len > 0) {
                const io = self.scheduler.options.io orelse
                    std.Io.Threaded.global_single_threaded.io();
                const rel = std.mem.trimStart(u8, spec.path, "./");
                const prefix = project_workflows.WORKFLOWS_REL_DIR ++ "/";
                if (!std.mem.startsWith(u8, rel, prefix)) {
                    return .{
                        .refused = "workflow.start: nested path must live inside .ymir/workflows/",
                    };
                }
                const file_part = rel[prefix.len..];
                const stem = if (std.mem.endsWith(u8, file_part, ".zon"))
                    file_part[0 .. file_part.len - 4]
                else if (std.mem.endsWith(u8, file_part, ".lua"))
                    file_part[0 .. file_part.len - 4]
                else
                    return .{
                        .refused = "workflow.start: nested path must end with .zon or .lua",
                    };
                const res = project_workflows.load_project_workflow(
                    arena,
                    io,
                    self.cwd,
                    stem,
                ) catch |err| return map_err(err);
                switch (res) {
                    .ok => |loaded| {
                        wf_code = loaded.code;
                        wf_path = loaded.path;
                        zon_source = loaded.zon_source;
                    },
                    .not_found => {
                        const msg = try std.fmt.allocPrint(
                            arena,
                            "workflow.start: nested workflow path \"{s}\" not found",
                            .{spec.path},
                        );
                        return .{ .refused = msg };
                    },
                    .refused => |ref| return .{ .refused = ref.detail },
                }
            }
            if (wf_code.len == 0) {
                return .{ .refused = "workflow.start: nested workflow resolved empty code" };
            }
            const wf_args = switch (try self.nested_args(arena, spec, zon_source)) {
                .ok => |json| json,
                .refused => |why| return .{ .refused = why },
            };
            const subagent_name = @import("subagent_name.zig");
            var nested_label: []const u8 = "";
            var nested_task: []const u8 = "";
            if (spec.args_json.len > 0) {
                if (std.json.parseFromSliceLeaky(
                    std.json.Value,
                    arena,
                    spec.args_json,
                    .{},
                )) |parsed| {
                    if (parsed == .object) {
                        if (parsed.object.get("name")) |nv| {
                            if (nv == .string and nv.string.len > 0) nested_label = nv.string;
                        } else if (parsed.object.get("title")) |tv| {
                            if (tv == .string and tv.string.len > 0) nested_label = tv.string;
                        } else if (parsed.object.get("label")) |lv| {
                            if (lv == .string and lv.string.len > 0) nested_label = lv.string;
                        }
                        const task_keys = [_][]const u8{
                            "task", "brief", "goal", "issue", "prompt",
                        };
                        for (task_keys) |tk| {
                            if (parsed.object.get(tk)) |tv| {
                                if (tv == .string and tv.string.len > 0) {
                                    nested_task = tv.string;
                                    break;
                                }
                            }
                        }
                    }
                } else |_| {}
            }
            const kind_name = if (spec.name.len > 0) spec.name else "nested-workflow";
            const display_name = try subagent_name.resolve_workflow(
                arena,
                nested_label,
                kind_name,
                nested_task,
            );
            const coord = try self.coordinator_of(arena);
            if (try coord.chain_spawn_refusal(arena, .workflow, self.model, false)) |why| {
                return .{ .refused = try arena.print("workflow.start: {s}", .{why}) };
            }
            const wf_run: run_module.Run = .{
                .role = .workflow,
                .worktree = false,
                .id = spec.id,
                .name = display_name,
                .parent = self.owner,
                .cwd = self.cwd,
                .task = if (nested_task.len > 0) nested_task else display_name,
                .model = self.model,
                .skills = self.skills,
                .policy = self.policy,
                .workflow_code = wf_code,
                .workflow_path = wf_path,
                .workflow_name = spec.name,
                .workflow_args = wf_args,
                .workflow_depth = spec.depth,
            };
            const reply = direct_request(self, arena, .{
                .kind = .start,
                .run = wf_run,
            }) catch |err| return if (err == error.OutOfMemory)
                error.OutOfMemory
            else
                error.Failed;
            if (!reply.ok) {
                return .{
                    .refused = if (reply.@"error".len > 0)
                        reply.@"error"
                    else
                        "nested workflow start refused",
                };
            }
            return .{ .ok = try arena.dupe(u8, spec.id) };
        }

        fn dispatch_remote(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            target: []const u8,
            spec: workflow_runtime.RemoteSpec,
        ) workflow_runtime.CallbackError!workflow_runtime.StartResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const coord = try self.coordinator_of(arena);
            const spawn_role: run_module.Role = switch (spec) {
                .workflow => .workflow,
                .child => .subagent,
            };
            const spawn_model: []const u8 = switch (spec) {
                .workflow => self.model,
                .child => |c| if (c.model.len > 0) c.model else self.model,
            };
            const spawn_wt: bool = switch (spec) {
                .workflow => false,
                .child => |c| c.worktree,
            };
            if (try coord.chain_spawn_refusal(arena, spawn_role, spawn_model, spawn_wt)) |why| {
                return .{ .refused = try arena.print("dispatch_remote: {s}", .{why}) };
            }
            const hooks = self.scheduler.options.workflow_hooks orelse return .{
                .refused = "remote target requested but no remote dispatch transport is wired",
            };
            const f = hooks.dispatch_remote orelse return .{
                .refused = "remote target requested but no remote dispatch transport is wired",
            };
            return f(hooks.ctx, arena, target, spec);
        }
        fn child_work_dir(
            self: *const @This(),
            arena: std.mem.Allocator,
            child_id: []const u8,
        ) workflow_runtime.CallbackError![]const u8 {
            if (child_id.len > 0) {
                if (self.scheduler.actor.find(child_id)) |ci| {
                    const r = self.scheduler.actor.get(ci);
                    if (r.wt_path.len > 0) return arena.dupe(u8, r.wt_path);
                    if (r.cwd.len > 0) return arena.dupe(u8, r.cwd);
                }
                if (db_module.run_get(self.scheduler.db, arena, child_id) catch |err|
                    return map_err(err)) |found|
                {
                    if (found.wt_path.len > 0) return found.wt_path;
                    if (found.cwd.len > 0) return found.cwd;
                }
            }
            return arena.dupe(u8, self.cwd);
        }

        fn inspect_tree(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            target: CheckTarget,
        ) workflow_runtime.CallbackError!TreeState {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.scheduler.options.workflow_hooks) |hooks| {
                if (hooks.inspect_tree) |f| return f(hooks.ctx, arena, target);
            }
            const dir = try self.child_work_dir(arena, target.child_id);
            if (dir.len > 0) {
                const io = self.scheduler.options.io orelse
                    std.Io.Threaded.global_single_threaded.io();
                if (try git_facts.read(arena, io, dir)) |facts| {
                    return .{
                        .branch = if (facts.branch.len > 0)
                            facts.branch
                        else if (target.branch.len > 0)
                            target.branch
                        else
                            "detached",
                        .dirty = (facts.dirty orelse 0) > 0,
                    };
                }
            }
            return .{
                .branch = if (target.branch.len > 0) target.branch else "detached",
                .dirty = false,
            };
        }

        fn run_check(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            target: CheckTarget,
        ) workflow_runtime.CallbackError!CheckResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.scheduler.options.workflow_hooks) |hooks| {
                if (hooks.run_check) |f| return f(hooks.ctx, arena, target);
            }
            return .missing_config;
        }
    };

    const verb_cleanup = struct {
        fn call(
            raw: ?*anyopaque,
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) workflow_runtime.CallbackError!workflow_journal.Outcome {
            const self: *Ctx = @ptrCast(@alignCast(raw.?));
            return workflow_cleanup.run_cleanup(.{
                .scheduler = self.scheduler,
                .owner = self.owner,
                .project_root = self.cwd,
            }, arena, input_json);
        }
    }.call;

    const verb_handoff = struct {
        const HandoffOk = struct {
            ok: bool = true,
            run: []const u8,
            text: []const u8,
        };
        const HandoffErr = struct {
            ok: bool = false,
            @"error": []const u8,
        };

        fn parse_of(
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) std.mem.Allocator.Error![]const u8 {
            const parsed = std.json.parseFromSlice(
                std.json.Value,
                arena,
                input_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return "",
            };
            if (parsed.value != .object) return "";
            const val = parsed.value.object.get("of") orelse return "";
            if (val != .string) return "";
            return val.string;
        }

        fn call(
            raw: ?*anyopaque,
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) workflow_runtime.CallbackError!workflow_journal.Outcome {
            const self: *Ctx = @ptrCast(@alignCast(raw.?));
            const of = try parse_of(arena, input_json);
            const res = try self.collect_handoff(arena, of);
            if (res.failed) {
                const json = try std.json.Stringify.valueAlloc(arena, HandoffErr{
                    .@"error" = res.text,
                }, .{});
                return .{ .failed = .{ .cause = .refused, .result = json } };
            }
            const target = std.mem.trim(u8, of, " \t\r\n");
            const json = try std.json.Stringify.valueAlloc(arena, HandoffOk{
                .run = target,
                .text = res.text,
            }, .{});
            return .{ .done = json };
        }
    }.call;

    const parse_check_target = struct {
        fn parse(
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) std.mem.Allocator.Error!CheckTarget {
            const parsed = std.json.parseFromSlice(
                std.json.Value,
                arena,
                input_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .child_id = "" },
            };
            if (parsed.value != .object) return .{ .child_id = "" };
            const obj = parsed.value.object;
            const child_id: []const u8 = blk: {
                for ([_][]const u8{ "run", "of", "child" }) |key| {
                    if (obj.get(key)) |v| {
                        if (v == .string and v.string.len > 0) break :blk v.string;
                    }
                }
                break :blk "";
            };
            const branch: []const u8 = if (obj.get("branch")) |v|
                (if (v == .string) v.string else "")
            else
                "";
            const head: []const u8 = if (obj.get("head")) |v|
                (if (v == .string) v.string else "")
            else
                "";
            return .{
                .child_id = child_id,
                .branch = branch,
                .head = head,
            };
        }
    }.parse;

    const verb_check = struct {
        const CheckJson = struct {
            ok: bool,
            status: workflow_journal.CheckStatus,
            summary: []const u8,
            exit: ?i32 = null,
        };

        fn call(
            raw: ?*anyopaque,
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) workflow_runtime.CallbackError!workflow_journal.Outcome {
            const self: *Ctx = @ptrCast(@alignCast(raw.?));
            const target = try parse_check_target(arena, input_json);
            const res = try Ctx.run_check(self, arena, target);
            const payload: CheckJson = switch (res) {
                .passed => .{
                    .ok = true,
                    .status = .passed,
                    .summary = "checks passed",
                    .exit = 0,
                },
                .failed => |f| .{
                    .ok = false,
                    .status = .failed,
                    .summary = if (f.output.len > 0) f.output else "checks failed",
                    .exit = f.exit_code,
                },
                .missing_config => .{
                    .ok = false,
                    .status = .skipped,
                    .summary = "no project check command configured",
                },
            };
            const json = try std.json.Stringify.valueAlloc(arena, payload, .{
                .emit_null_optional_fields = false,
            });
            return .{ .done = json };
        }
    }.call;

    const verb_inspect_tree = struct {
        const InspectTreeJson = struct {
            clean: bool,
            branch: []const u8,
            head: []const u8,
            changed_files: ?[]const []const u8 = null,
        };

        fn call(
            raw: ?*anyopaque,
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) workflow_runtime.CallbackError!workflow_journal.Outcome {
            const self: *Ctx = @ptrCast(@alignCast(raw.?));
            const target = try parse_check_target(arena, input_json);
            if (self.scheduler.options.workflow_hooks) |hooks| {
                if (hooks.inspect_tree != null) {
                    const state = try Ctx.inspect_tree(self, arena, target);
                    const json = try std.json.Stringify.valueAlloc(arena, InspectTreeJson{
                        .clean = !state.dirty,
                        .branch = state.branch,
                        .head = target.head,
                    }, .{ .emit_null_optional_fields = false });
                    return .{ .done = json };
                }
            }
            const dir = try self.child_work_dir(arena, target.child_id);
            if (dir.len > 0) {
                const io = self.scheduler.options.io orelse
                    std.Io.Threaded.global_single_threaded.io();
                if (try git_facts.read(arena, io, dir)) |facts| {
                    const branch = if (facts.branch.len > 0)
                        facts.branch
                    else if (target.branch.len > 0)
                        target.branch
                    else
                        "detached";
                    const json = try std.json.Stringify.valueAlloc(arena, InspectTreeJson{
                        .clean = (facts.dirty orelse 0) == 0,
                        .branch = branch,
                        .head = facts.head,
                        .changed_files = if (facts.files.len > 0) facts.files else null,
                    }, .{ .emit_null_optional_fields = false });
                    return .{ .done = json };
                }
            }
            const json = try std.json.Stringify.valueAlloc(arena, InspectTreeJson{
                .clean = true,
                .branch = if (target.branch.len > 0) target.branch else "detached",
                .head = target.head,
            }, .{ .emit_null_optional_fields = false });
            return .{ .done = json };
        }
    }.call;

    const verb_msg = struct {
        const MsgOk = struct {
            ok: bool = true,
            id: i64,
            to: []const u8,
        };
        const MsgErr = struct {
            ok: bool = false,
            @"error": []const u8,
        };

        fn call(
            raw: ?*anyopaque,
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) workflow_runtime.CallbackError!workflow_journal.Outcome {
            const self: *Ctx = @ptrCast(@alignCast(raw.?));
            const parsed = std.json.parseFromSlice(
                std.json.Value,
                arena,
                input_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const out = try std.json.Stringify.valueAlloc(
                        arena,
                        MsgErr{ .@"error" = "msg: invalid arguments" },
                        .{},
                    );
                    return .{ .done = out };
                },
            };
            const obj = if (parsed.value == .object) parsed.value.object else {
                const out = try std.json.Stringify.valueAlloc(
                    arena,
                    MsgErr{ .@"error" = "msg: table argument required" },
                    .{},
                );
                return .{ .done = out };
            };
            const to = if (obj.get("to")) |v| (if (v == .string) v.string else "") else "";
            const text = if (obj.get("text")) |v| (if (v == .string) v.string else "") else "";
            if (to.len == 0 or text.len == 0) {
                const out = try std.json.Stringify.valueAlloc(
                    arena,
                    MsgErr{ .@"error" = "msg: to and text are required" },
                    .{},
                );
                return .{ .done = out };
            }
            const target_idx = self.scheduler.actor.find(to);
            const allowed = if (target_idx) |ci| blk: {
                const target = self.scheduler.actor.get(ci);
                break :blk std.mem.eql(u8, target.parent, self.owner) or
                    std.mem.eql(u8, target.id, self.parent);
            } else std.mem.eql(u8, to, self.parent);
            if (!allowed) {
                const out = try std.json.Stringify.valueAlloc(
                    arena,
                    MsgErr{ .@"error" = "msg: target must be a child or parent of this workflow" },
                    .{},
                );
                return .{ .done = out };
            }
            const now_ms = self.scheduler.clock.wall_ms();
            const mail_id = db_module.mail_send(self.scheduler.db, .{
                .event_kind = .steer,
                .sender = self.owner,
                .recipient = to,
                .text = text,
            }, now_ms) catch |err| return Ctx.map_err(err);
            if (target_idx) |ci| {
                self.scheduler.send(.{ .mail = .{ .run = ci, .sender = self.owner } }) catch |err| {
                    std.log.warn("workflow msg wake for {s} failed: {t}", .{ to, err });
                };
            }
            if (self.scheduler.options.ring) |r| r.ring_fn(r.context, to);
            const out = try std.json.Stringify.valueAlloc(
                arena,
                MsgOk{ .id = mail_id, .to = to },
                .{},
            );
            return .{ .done = out };
        }
    }.call;

    const verb_cancel = struct {
        const CancelOk = struct {
            ok: bool = true,
            run: []const u8,
            state: []const u8,
        };
        const CancelErr = struct {
            ok: bool = false,
            @"error": []const u8,
        };

        fn call(
            raw: ?*anyopaque,
            arena: std.mem.Allocator,
            input_json: []const u8,
        ) workflow_runtime.CallbackError!workflow_journal.Outcome {
            const self: *Ctx = @ptrCast(@alignCast(raw.?));
            const parsed = std.json.parseFromSlice(
                std.json.Value,
                arena,
                input_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const out = try std.json.Stringify.valueAlloc(
                        arena,
                        CancelErr{ .@"error" = "cancel: invalid arguments" },
                        .{},
                    );
                    return .{ .done = out };
                },
            };
            const obj = if (parsed.value == .object) parsed.value.object else {
                const out = try std.json.Stringify.valueAlloc(
                    arena,
                    CancelErr{ .@"error" = "cancel: table argument required" },
                    .{},
                );
                return .{ .done = out };
            };
            const run_id = blk: {
                if (obj.get("run")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
                if (obj.get("id")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
                break :blk "";
            };
            const reason = if (obj.get("reason")) |v| (if (v == .string) v.string else "") else "";
            if (run_id.len == 0) {
                const out = try std.json.Stringify.valueAlloc(
                    arena,
                    CancelErr{ .@"error" = "cancel: run id is required" },
                    .{},
                );
                return .{ .done = out };
            }
            const ci = self.scheduler.actor.find(run_id) orelse {
                const out = try std.json.Stringify.valueAlloc(
                    arena,
                    CancelErr{ .@"error" = "cancel: child run not found" },
                    .{},
                );
                return .{ .done = out };
            };
            const child = self.scheduler.actor.get(ci);
            if (!std.mem.eql(u8, child.parent, self.owner)) {
                const out = try std.json.Stringify.valueAlloc(
                    arena,
                    CancelErr{ .@"error" = "cancel: run is not a child of this workflow" },
                    .{},
                );
                return .{ .done = out };
            }
            if (child.state.live()) {
                self.scheduler.send(.{ .cancel = .{ .run = ci, .reason = reason } }) catch |err| {
                    std.log.warn("workflow cancel for {s} failed: {t}", .{ run_id, err });
                };
            }
            const state_name = @tagName(self.scheduler.actor.get(ci).state);
            const out = try std.json.Stringify.valueAlloc(
                arena,
                CancelOk{ .run = run_id, .state = state_name },
                .{},
            );
            return .{ .done = out };
        }
    }.call;

    var ctx: Ctx = .{
        .scheduler = scheduler,
        .owner = owner,
        .parent = parent,
        .session = session,
        .cwd = cwd,
        .policy = policy,
        .skills = skills,
        .model = model,
        .plan_id = plan_id,
        .home = scheduler.options.home,
        .prompts_arena = .init(gpa),
    };
    defer ctx.prompts_arena.deinit();
    var meta_arena: std.heap.ArenaAllocator = .init(gpa);
    defer meta_arena.deinit();
    const meta = workflow_journal.load_run_meta(
        scheduler.db,
        meta_arena.allocator(),
        owner,
    ) catch |err| meta_err: {
        std.log.warn(
            "subagents: workflow run meta load for {s} failed: {t}",
            .{ owner, err },
        );
        break :meta_err null;
    };
    const verbs = [_]workflow_runtime.VerbHandler{
        .{
            .verb = .cleanup,
            .name = "cleanup",
            .call = verb_cleanup,
            .ctx = &ctx,
            .side_effect_kind = .cleanup_mutation,
        },
        .{
            .verb = .handoff,
            .name = "handoff",
            .call = verb_handoff,
            .ctx = &ctx,
        },
        .{
            .verb = .check,
            .name = "check",
            .call = verb_check,
            .ctx = &ctx,
            .safe_to_repeat = true,
        },
        .{
            .verb = .inspect_tree,
            .name = "inspect_tree",
            .call = verb_inspect_tree,
            .ctx = &ctx,
            .safe_to_repeat = true,
        },
        .{
            .verb = .msg,
            .name = "msg",
            .call = verb_msg,
            .ctx = &ctx,
            .side_effect_kind = .mail_sent,
        },
        .{
            .verb = .cancel,
            .name = "cancel",
            .call = verb_cancel,
            .ctx = &ctx,
            .side_effect_kind = .external_verb,
        },
    };
    const has_remote_hook = scheduler.options.workflow_hooks != null and
        scheduler.options.workflow_hooks.?.dispatch_remote != null;
    var outcome = workflow_runtime.replay(gpa, .{
        .db = scheduler.db,
        .owner = owner,
        .code = code,
        .args_json = args_json,
        .now_ms = scheduler.clock.wall_ms(),
        .callbacks = .{
            .ctx = &ctx,
            .start_child = Ctx.start_child,
            .lookup_child = Ctx.lookup_child,
            .list_children = Ctx.list_children,
            .read_mail = Ctx.read_mail,
            .send_decide = Ctx.send_decide,
            .lookup_reply = Ctx.lookup_reply,
            .find_call = Ctx.find_call,
            .current_revision = Ctx.current_revision,
            .start_workflow = Ctx.start_workflow,
            .dispatch_remote = if (has_remote_hook) Ctx.dispatch_remote else null,
        },
        .verbs = &verbs,
        .exec_mode = runtime_exec_mode(exec_mode),
        .source_revision = if (meta) |m| m.source_revision else .latest,
        .enqueued_commit = if (meta) |m| m.enqueued_commit else "",
        .depth = wf_depth,
    }) catch |err| {
        var buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "workflow replay failed: {t}",
            .{err},
        ) catch "workflow replay failed";
        scheduler.send(.{ .turn_ended = .{
            .run = index,
            .end = .{ .failed = .{ .cause = .other, .@"error" = msg } },
        } }) catch |send_err| {
            std.log.warn(
                "subagents: workflow fail notice for {s} failed: {t}",
                .{ owner, send_err },
            );
        };
        return;
    };
    defer outcome.deinit(gpa);

    switch (outcome) {
        .stage => |st| {
            const wf = scheduler.actor.get(index);
            if (exec_mode == .inline_background and scheduler.inline_solo_actor(owner) == null) {
                const refusal = ctx.solo_refusal(meta_arena.allocator(), wf.worktree) catch |err| {
                    scheduler.fail_inline_stage(index, owner, "inline stage policy failed", err);
                    return;
                };
                if (refusal) |why| {
                    scheduler.send(.{ .turn_ended = .{
                        .run = index,
                        .end = .{ .failed = .{ .cause = .other, .@"error" = why } },
                    } }) catch |err| {
                        std.log.warn(
                            "subagents: workflow fail notice for {s} failed: {t}",
                            .{ owner, err },
                        );
                    };
                    return;
                }
            }
            wf.inline_stage_seq = st.step_seq;
            wf.inline_stage_verb = st.kind;
            wf.set(gpa, "inline_stage_key", st.step_key) catch |err| {
                scheduler.fail_inline_stage(index, owner, "inline_stage_key set failed", err);
                return;
            };
            const plan_step = scheduler.pick_workflow_stage_step(
                wf.plan,
                st.stage_index,
                st.kind,
            );
            scheduler.set_inline_stage(owner, st, plan_step) catch |err| {
                scheduler.fail_inline_stage(index, owner, "inline stage store failed", err);
                return;
            };
            scheduler.send(.{ .turn_ended = .{
                .run = index,
                .end = .{ .wait = .{ .kind = .none, .arg = st.step_key, .until_ms = 0 } },
            } }) catch |err| {
                scheduler.fail_inline_stage(index, owner, "inline stage sleep failed", err);
                return;
            };
            scheduler.persist(index) catch |err| {
                std.log.warn(
                    "subagents: inline stage persist for {s} failed: {t}",
                    .{ owner, err },
                );
            };
            if (exec_mode == .inline_background) {
                scheduler.dispatch_inline_background_stage(index, owner, st) catch |err| {
                    std.log.warn(
                        "subagents: inline_background dispatch for {s} failed: {t}",
                        .{ owner, err },
                    );
                };
            }
            return;
        },
        .done, .failed, .wait => {
            const wf = scheduler.actor.get(index);
            wf.inline_stage_seq = null;
            wf.inline_stage_verb = null;
            wf.set(gpa, "inline_stage_key", "") catch |err| {
                std.log.warn(
                    "subagents: clear inline_stage_key for {s} failed: {t}",
                    .{ owner, err },
                );
            };
            scheduler.clear_inline_stage(owner);
            if (outcome != .wait) scheduler.clear_inline_solo_actor(owner);
        },
    }

    var wf_report: ?run_module.Report = null;
    if (outcome == .done) {
        const wf_run = scheduler.actor.get(index);
        const now_ms = @max(scheduler.clock.wall_ms(), wf_run.previous_ended_ms + 1);
        const full_text = outcome.done;
        const handoff_status = workflow_handoff_status(scheduler.gpa, full_text);
        wf_report = handoff_status;
        if (full_text.len > 0) {
            db_module.result_put(scheduler.db, owner, now_ms, full_text) catch |err| {
                std.log.warn("subagents: workflow result_put for {s} failed: {t}", .{ owner, err });
            };
            var body = full_text;
            if (body.len > db_module.HANDOFF_BODY_BYTES_MAX) {
                var cut = db_module.HANDOFF_BODY_BYTES_MAX;
                while (cut > 0 and (body[cut] & 0xC0) == 0x80) : (cut -= 1) {}
                body = body[0..cut];
            }
            db_module.handoff_put(scheduler.db, .{
                .run = owner,
                .status = handoff_status,
                .summary = run_module.Run.first_line(full_text),
                .body = body,
                .created_at = now_ms,
            }) catch |err| {
                std.log.warn(
                    "subagents: workflow handoff_put for {s} failed: {t}",
                    .{ owner, err },
                );
            };
        }
    }

    if (wf_report) |report_status| {
        scheduler.send(.{ .report = .{ .run = index, .status = report_status } }) catch |err| {
            std.log.warn("subagents: workflow report for {s} failed: {t}", .{ owner, err });
        };
    }

    const end: actor_module.TurnEnd = switch (outcome) {
        .done => |text| .{ .done = text },
        .failed => |err_text| .{ .failed = .{ .cause = .other, .@"error" = err_text } },
        .wait => |w| .{ .wait = .{
            .kind = w.kind,
            .arg = w.arg,
            .until_ms = w.until_ms,
            .any_child = w.any_child,
        } },
        .stage => unreachable,
    };
    scheduler.send(.{ .turn_ended = .{ .run = index, .end = end } }) catch |err| {
        std.log.warn("subagents: workflow turn_ended for {s} failed: {t}", .{ owner, err });
    };
}

fn workflow_handoff_status(gpa: std.mem.Allocator, full_text: []const u8) run_module.Report {
    if (full_text.len == 0) return .pass;
    const Parsed = struct {
        ok: ?bool = null,
        status: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Parsed, gpa, full_text, .{
        .ignore_unknown_fields = true,
    }) catch return .pass;
    defer parsed.deinit();
    if (parsed.value.status) |s| {
        if (std.meta.stringToEnum(run_module.Report, s) == .blocked) return .blocked;
    }
    if (parsed.value.ok == false) return .issues;
    return .pass;
}

fn fail_inline_stage(
    scheduler: *Scheduler,
    index: u32,
    owner: []const u8,
    context: []const u8,
    err: Error,
) void {
    const wf = scheduler.actor.get(index);
    wf.inline_stage_seq = null;
    wf.inline_stage_verb = null;
    scheduler.clear_inline_stage(owner);
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s}: {t}", .{ context, err }) catch context;
    scheduler.send(.{ .turn_ended = .{
        .run = index,
        .end = .{ .failed = .{ .cause = .other, .@"error" = msg } },
    } }) catch |send_err| {
        std.log.warn("subagents: workflow fail notice for {s} failed: {t}", .{ owner, send_err });
    };
}

/// Wakes any recovered/adopted sleeping workflow whose waited condition already happened.
fn wake_ready_workflows(scheduler: *Scheduler, effects: *Effects) Error!void {
    const now_ms = scheduler.clock.wall_ms();
    for (scheduler.actor.entries.items, 0..) |entry, i| {
        const run = &entry.run;
        if (run.role != .workflow or run.state != .sleeping) continue;
        const idx: u32 = @intCast(i);
        if (run.wait_kind != .paused and run.wait_kind != .limit and
            run.wait_until > 0 and now_ms >= run.wait_until)
        {
            try scheduler.actor.wake(idx, .time, effects);
            continue;
        }
        switch (run.wait_kind) {
            .subagent => {
                const live = if (scheduler.actor.find(run.wait_arg)) |other|
                    scheduler.actor.get(other).state.live()
                else
                    false;
                if (!live) {
                    const arg_copy = try scheduler.gpa.dupe(u8, run.wait_arg);
                    defer scheduler.gpa.free(arg_copy);
                    try scheduler.actor.wake(idx, .{ .subagent_ended = arg_copy }, effects);
                }
            },
            .children => {
                if (scheduler.actor.live_children(idx) == 0) {
                    try scheduler.actor.wake(idx, .children_ended, effects);
                } else if (run.wait_any_child) {
                    if (run.wait_arg.len > 0) {
                        var it = std.mem.splitScalar(u8, run.wait_arg, ',');
                        while (it.next()) |cid| {
                            if (cid.len == 0) continue;
                            const live = if (scheduler.actor.find(cid)) |other|
                                scheduler.actor.get(other).state.live()
                            else
                                false;
                            if (!live) {
                                const cid_copy = try scheduler.gpa.dupe(u8, cid);
                                defer scheduler.gpa.free(cid_copy);
                                try scheduler.actor.wake(
                                    idx,
                                    .{ .subagent_ended = cid_copy },
                                    effects,
                                );
                                break;
                            }
                        }
                    } else {
                        for (scheduler.actor.entries.items) |child_entry| {
                            const c = &child_entry.run;
                            if (std.mem.eql(u8, c.parent, run.id) and c.state.terminal()) {
                                const cid_copy = try scheduler.gpa.dupe(u8, c.id);
                                defer scheduler.gpa.free(cid_copy);
                                try scheduler.actor.wake(
                                    idx,
                                    .{ .subagent_ended = cid_copy },
                                    effects,
                                );
                                break;
                            }
                        }
                    }
                }
            },
            .reply => {
                if (std.fmt.parseInt(i64, run.wait_arg, 10)) |call_id| {
                    if (try db_module.answer_of(scheduler.db, call_id) != null) {
                        const arg_copy = try scheduler.gpa.dupe(u8, run.wait_arg);
                        defer scheduler.gpa.free(arg_copy);
                        try scheduler.actor.wake(idx, .{ .answer = arg_copy }, effects);
                    }
                } else |_| {}
            },
            else => {},
        }
    }
}

/// Wakes any descendant of `root_index` that is still paused by `.host_restart`, keeping
/// manually paused children untouched. Called when a workflow is explicitly resumed or patched.
pub fn wake_host_paused_descendants(scheduler: *Scheduler, root_index: u32) Error!void {
    const root_id = scheduler.actor.get(root_index).id;
    var to_wake: [64]u32 = undefined;
    var count: usize = 0;
    for (scheduler.actor.entries.items, 0..) |entry, i| {
        const idx: u32 = @intCast(i);
        if (idx == root_index or entry.gone) continue;
        const child = &entry.run;
        if (child.state != .sleeping or
            child.wait_kind != .paused or
            child.pause_cause != .host_restart) continue;
        if (!is_actor_descendant(&scheduler.actor, idx, root_id)) continue;
        if (count >= to_wake.len) break;
        to_wake[count] = idx;
        count += 1;
    }
    for (to_wake[0..count]) |idx| {
        scheduler.send(.{ .@"resume" = .{
            .run = idx,
            .text = "",
        } }) catch |err| switch (err) {
            error.CleanupBusy => {},
            else => |other| return other,
        };
    }
}

fn is_actor_descendant(actor: *Actor, child_index: u32, ancestor_id: []const u8) bool {
    var parent = actor.get(child_index).parent;
    var depth: u32 = 0;
    while (depth < actor_module.DEPTH_MAX) : (depth += 1) {
        if (parent.len == 0) return false;
        if (std.mem.eql(u8, parent, ancestor_id)) return true;
        const parent_idx = actor.find(parent) orelse return false;
        parent = actor.get(parent_idx).parent;
    }
    return false;
}

/// When the nearest live ancestor (such as `main`) resumes a descendant whose direct parent and
/// every intermediate ancestor up to `sender` have ended (terminal with no pending retry),
/// transfers `run.parent` to `sender` so completion notices and `msg{to="parent"}` reach `sender`.
/// Leaves `run.parent` untouched if any live or retrying intermediate still sits below `sender`.
pub fn reparent_if_parent_ended(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    index: u32,
    sender: []const u8,
) Error!void {
    if (sender.len == 0) return;
    const run = scheduler.actor.get(index);
    if (std.mem.eql(u8, run.parent, sender)) return;
    if (run.parent.len == 0 or std.mem.startsWith(u8, run.parent, actor_module.SESSION_PREFIX)) {
        return;
    }
    var cur = run.parent;
    var reached_sender = false;
    for (0..actor_module.DEPTH_MAX) |_| {
        var stmt = try scheduler.db.prepare(
            "SELECT parent, state, coalesce(json_extract(data, '$.retry_at'), 0) " ++
                "FROM run WHERE id = ?1",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, cur);
        if (!try stmt.step()) return;
        const state = std.meta.stringToEnum(run_module.State, stmt.column_text(1)) orelse return;
        const retry_at = stmt.column_int(2);
        if (!state.terminal() or retry_at != 0) return;
        const parent_of_cur = stmt.column_text(0);
        if (std.mem.eql(u8, parent_of_cur, sender)) {
            reached_sender = true;
            break;
        }
        if (parent_of_cur.len == 0 or
            std.mem.startsWith(u8, parent_of_cur, actor_module.SESSION_PREFIX))
        {
            return;
        }
        cur = try arena.dupe(u8, parent_of_cur);
    }
    if (!reached_sender) return;
    const next_parent = try scheduler.gpa.dupe(u8, sender);
    const old_parent = run.parent;
    run.parent = next_parent;
    scheduler.persist(index) catch |err| {
        run.parent = old_parent;
        scheduler.gpa.free(next_parent);
        return err;
    };
    scheduler.gpa.free(old_parent);
    if (scheduler.options.updated) |sink| {
        sink.publish(run, scheduler.actor.session_of(index));
    }
}

/// The callbacks of a dry replay: every effect is refused; only the owner's mail is read.
const DryReplayContext = struct {
    scheduler: *Scheduler,
    owner: []const u8,

    fn no_start(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: workflow_runtime.ChildSpec,
    ) workflow_runtime.CallbackError!workflow_runtime.StartResult {
        return .{ .refused = "dry replay forbids effects" };
    }
    fn no_lookup(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
    ) workflow_runtime.CallbackError!?workflow_runtime.ChildStatus {
        return null;
    }
    fn no_list(
        _: *anyopaque,
        _: std.mem.Allocator,
    ) workflow_runtime.CallbackError![]const workflow_runtime.ChildStatus {
        return &.{};
    }
    fn no_cleanup(
        _: ?*anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
    ) workflow_runtime.CallbackError!workflow_journal.Outcome {
        return .{ .failed = .{
            .cause = .@"error",
            .result = "{\"ok\":false,\"error\":\"dry replay forbids effects\"}",
        } };
    }
    fn no_handoff(
        _: ?*anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
    ) workflow_runtime.CallbackError!workflow_journal.Outcome {
        return .{ .failed = .{
            .cause = .@"error",
            .result = "{\"ok\":false,\"error\":\"dry replay forbids effects\"}",
        } };
    }
    fn read_mail(
        raw: *anyopaque,
        mail_arena: std.mem.Allocator,
    ) workflow_runtime.CallbackError![]const workflow_runtime.MailItem {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var stmt = self.scheduler.db.prepare(
            "SELECT id, sender, text, coalesce(kind, ''), coalesce(run, ''), at " ++
                "FROM mail WHERE recipient = ?1 ORDER BY id ASC LIMIT 256",
        ) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
        defer stmt.finalize();
        stmt.bind_text(1, self.owner) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
        var list: std.ArrayList(workflow_runtime.MailItem) = .empty;
        while (stmt.step() catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed)
        {
            try list.append(mail_arena, .{
                .id = stmt.column_int(0),
                .sender = try mail_arena.dupe(u8, stmt.column_text(1)),
                .text = try mail_arena.dupe(u8, stmt.column_text(2)),
                .kind = try mail_arena.dupe(u8, stmt.column_text(3)),
                .run = try mail_arena.dupe(u8, stmt.column_text(4)),
                .at = stmt.column_int(5),
            });
        }
        return list.items;
    }
};

/// Dry-replays `code` for workflow `owner` with no effects: against its journal for a patch, or
/// from the start for a new run (C21). Returns the refusal (the line and the reason), or null.
pub fn dry_run_workflow(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    owner: []const u8,
    code: []const u8,
    args_json: []const u8,
    exec_mode: run_module.ExecMode,
) Error!?[]const u8 {
    if (code.len == 0) return null;
    const gpa = scheduler.gpa;
    var ctx: DryReplayContext = .{ .scheduler = scheduler, .owner = owner };
    const verbs = [_]workflow_runtime.VerbHandler{
        .{
            .verb = .cleanup,
            .name = "cleanup",
            .call = DryReplayContext.no_cleanup,
            .ctx = &ctx,
        },
        .{
            .verb = .handoff,
            .name = "handoff",
            .call = DryReplayContext.no_handoff,
            .ctx = &ctx,
        },
        .{
            .verb = .check,
            .name = "check",
            .call = DryReplayContext.no_handoff,
            .ctx = &ctx,
            .safe_to_repeat = true,
        },
        .{
            .verb = .inspect_tree,
            .name = "inspect_tree",
            .call = DryReplayContext.no_handoff,
            .ctx = &ctx,
            .safe_to_repeat = true,
        },
        .{
            .verb = .msg,
            .name = "msg",
            .call = DryReplayContext.no_handoff,
            .ctx = &ctx,
            .side_effect_kind = .mail_sent,
        },
        .{
            .verb = .cancel,
            .name = "cancel",
            .call = DryReplayContext.no_handoff,
            .ctx = &ctx,
            .side_effect_kind = .external_verb,
        },
    };
    var dry = try workflow_runtime.dry_replay(gpa, .{
        .db = scheduler.db,
        .owner = owner,
        .code = code,
        .args_json = args_json,
        .now_ms = scheduler.clock.wall_ms(),
        .callbacks = .{
            .ctx = &ctx,
            .start_child = DryReplayContext.no_start,
            .lookup_child = DryReplayContext.no_lookup,
            .list_children = DryReplayContext.no_list,
            .read_mail = DryReplayContext.read_mail,
        },
        .verbs = &verbs,
        .exec_mode = runtime_exec_mode(exec_mode),
    });
    defer dry.deinit(gpa);
    return switch (dry) {
        .refused => |why| try arena.dupe(u8, why),
        .ok => null,
    };
}

/// The task of a new run that continues the branch of a run that cannot resume.
const REWORK_ON_BRANCH =
    "The branch `{s}` already holds the work of this task, from run {s}, which cannot continue. " ++
    "Your worktree starts from that branch. Do not do the task again: read the commits of the " ++
    "branch, then correct only what the feedback asks for.\n\n" ++
    "The task of that run, with the feedback:\n\n{s}";

/// The same for a run without a worktree.
const REWORK_IN_FOLDER =
    "The project folder already holds the work of this task, from run {s}, which cannot " ++
    "continue. Do not do the task again: read the changes in the folder, then correct only what " ++
    "the feedback asks for.\n\nThe task of that run, with the feedback:\n\n{s}";

/// Resumes the child run `id` of `owner` with `text` for a workflow stage that runs again.
/// False when the run cannot continue now (deleted, held by a cleanup check, or not live after
/// the resume): the caller starts a new run. A run that is already live took the text before:
/// a stage goes on only after its run ended, so this is the replay of a start that was cut.
pub fn resume_for_rework(
    scheduler: *Scheduler,
    owner: []const u8,
    id: []const u8,
    text: []const u8,
) Error!bool {
    if (text.len == 0) return false;
    const found = scheduler.find_for_resume(id) catch |err| switch (err) {
        error.RunsFull => return false,
        else => |rest| return rest,
    };
    const index = found orelse return false;
    const run = scheduler.actor.get(index);
    if (!std.mem.eql(u8, run.parent, owner)) return false;
    if (!run.state.live()) {
        if (run.cleanup == .deleted or scheduler.resume_waits(index)) return false;
        // A held resume leaves the old end in place, and the workflow would read it as the new
        // one.
        if (scheduler.options.cleaner) |cleaner| if (cleaner.reserves(index)) return false;
        try scheduler.send(.{ .@"resume" = .{ .run = index, .text = text, .rework = true } });
        if (!scheduler.actor.get(index).state.live()) return false;
    }
    // The report of the last turn is not about the rework: the run must report again.
    try scheduler.send(.{ .report = .{ .run = index, .status = .none } });
    return true;
}

/// What a patch of a workflow's code did.
pub const Patch = union(enum) {
    /// The new code is saved and the run resumed.
    resumed,
    /// The new code is saved; the resume waits for the cleanup check of the run.
    held,
    /// Nothing changed: the refusal text (the dry replay diverged, or a resume already waits).
    refused: []const u8,
    /// Nothing changed: the row with the new code was not written.
    save_failed: Error,
    /// The new code is saved; the resume failed. The code matches the journal before and after
    /// any step the resume ran, so it stays.
    resume_failed: Error,
};

/// Validates `new_code` against the workflow's journal via a side-effect-free dry replay.
/// On match, saves the new code first, then resumes the workflow: a failed save changes
/// nothing, and a failed resume keeps the saved code, which the journal matches.
pub fn patch_workflow(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    index: u32,
    new_code: []const u8,
) Error!Patch {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    const owner = try gpa.dupe(u8, run.id);
    defer gpa.free(owner);
    const args_json = try gpa.dupe(u8, run.workflow_args);
    defer gpa.free(args_json);

    // A second resume while one waits for the cleanup check is refused: refuse before any change.
    if (scheduler.resume_waits(index)) return .{ .refused = CLEANUP_BUSY };
    if (try scheduler.dry_run_workflow(
        arena,
        owner,
        new_code,
        args_json,
        run.exec_mode,
    )) |why| return .{ .refused = why };

    // The old code goes back with no allocation when the save fails.
    const code = try gpa.dupe(u8, new_code);
    const old_code = scheduler.actor.get(index).workflow_code;
    scheduler.actor.get(index).workflow_code = code;
    scheduler.persist(index) catch |err| {
        scheduler.actor.get(index).workflow_code = old_code;
        gpa.free(code);
        return .{ .save_failed = err };
    };
    gpa.free(old_code);

    try scheduler.wake_host_paused_descendants(index);
    scheduler.send(.{ .@"resume" = .{ .run = index, .text = "patch" } }) catch |err|
        return .{ .resume_failed = err };
    return if (scheduler.resume_waits(index)) .held else .resumed;
}

/// Adopts each live row (`queued`, `running`, `sleeping`) that no entry holds: an entry
/// that was never loaded, or a row that another writer left live. Each adoption writes an
/// `adopted` event. A running one has no process here: it exits with `LOST` (cause
/// `crash`), and its parent gets the end notice. A queued or sleeping one goes on as an
/// entry. Returns how many rows it adopted.
pub fn adopt(scheduler: *Scheduler) Error!u32 {
    const gpa = scheduler.gpa;
    const rows = try db_module.run_load(scheduler.db, gpa, true);
    defer gpa.free(rows);
    var taken: usize = 0;
    errdefer for (rows[taken..]) |*row| row.deinit(gpa);
    const now = scheduler.clock.wall_ms();
    var adopted: u32 = 0;
    for (rows) |*row| {
        const live = row.state.live() or row.retry_at != 0;
        const remote_active = if (scheduler.options.workflow_hooks) |hooks|
            if (hooks.is_remote_active) |f| f(hooks.ctx, row.id) else false
        else
            false;
        if (!live or remote_active or scheduler.actor.find(row.id) != null) {
            row.deinit(gpa);
            taken += 1;
            continue;
        }
        if (scheduler.actor.entries.items.len >= actor_module.RUNS_MAX) return error.RunsFull;
        try scheduler.actor.entries.append(gpa, .{ .run = row.*, .saved = row.state });
        taken += 1;
        adopted += 1;
        const index: u32 = @intCast(scheduler.actor.entries.items.len - 1);
        const run = scheduler.actor.get(index);
        var buffer: [64]u8 = undefined;
        const text = std.mem.print(
            &buffer,
            "no scheduler held its live row ({t})",
            .{run.state},
        ) catch unreachable;
        db_module.event_add(scheduler.db, now, run.id, .adopted, text) catch |err| {
            std.log.warn(
                "subagents: the adopted event of run {s} was not written: {t}",
                .{ run.id, err },
            );
        };
        if (run.state == .running) {
            scheduler.send_end(.{
                .exited = .{ .run = index, .why = LOST },
            });
        } else if (run.state == .sleeping and
            run.wait_kind == .paused and
            run.pause_cause == .host_restart)
        {
            scheduler.send(.{ .@"resume" = .{
                .run = index,
                .text = "",
            } }) catch |err| switch (err) {
                error.CleanupBusy => {},
                else => |other| return other,
            };
        }
    }
    assert(taken == rows.len);
    assert(adopted <= taken);
    if (adopted == 0) return 0;
    // Queued runs take free slots; timers that passed end.
    var effects: Effects = .{};
    try scheduler.wake_ready_workflows(&effects);
    try scheduler.actor.receive(.tick, now, &effects);
    try scheduler.run_effects(&effects, null);
    return adopted;
}

/// Pauses every running run with `.host_restart` before the host stops so the next host
/// resumes them automatically. Manually paused and other sleeping runs stay untouched.
pub fn pause_for_host_stop(scheduler: *Scheduler) void {
    for (0..scheduler.actor.entries.items.len) |index| {
        const idx: u32 = @intCast(index);
        if (scheduler.actor.get(idx).state != .running) continue;
        scheduler.send(.{ .pause = .{
            .run = idx,
            .reason = run_module.HOST_GONE,
            .cause = .host_restart,
        } }) catch |err| std.log.warn(
            "subagents: run {s} was not paused on host stop: {t}",
            .{ scheduler.actor.get(idx).id, err },
        );
    }
}

/// Loads the live runs after a restart. A run that was running lost its process with
/// the old host: it is queued again with the cause `host_restart`. A run paused because
/// the host stopped resumes through the normal resume path; manually paused and other
/// sleeping runs keep sleeping (they have no process); queued runs take slots again.
pub fn recover(scheduler: *Scheduler) Error!u32 {
    const gpa = scheduler.gpa;
    const live = try db_module.run_load(scheduler.db, gpa, true);
    defer gpa.free(live);
    var live_taken: usize = 0;
    errdefer for (live[live_taken..]) |*run| run.deinit(gpa);
    const first = scheduler.actor.entries.items.len;
    for (live) |run| {
        if (scheduler.actor.entries.items.len >= actor_module.RUNS_MAX) return error.RunsFull;
        try scheduler.actor.entries.append(gpa, .{ .run = run, .saved = run.state });
        live_taken += 1;
    }
    for (first..first + live.len) |index| {
        const idx: u32 = @intCast(index);
        const run = scheduler.actor.get(idx);
        if (run.state == .running) {
            scheduler.send_end(.{ .exited = .{
                .run = idx,
                .why = run_module.HOST_GONE,
            } });
        } else if (run.state == .sleeping and
            run.wait_kind == .paused and
            run.pause_cause == .host_restart)
        {
            try scheduler.send(.{ .@"resume" = .{
                .run = idx,
                .text = "",
            } });
        }
    }
    var effects: Effects = .{};
    try scheduler.wake_ready_workflows(&effects);
    try scheduler.actor.receive(.tick, scheduler.clock.wall_ms(), &effects);
    try scheduler.run_effects(&effects, null);
    assert(live_taken == live.len);
    return @intCast(live.len);
}

const testing = std.testing;

test "subagents scheduler: the end notice: status and result come before the answer" {
    var run: Run = .{
        .id = "yw_t",
        .state = .done,
        .report = .pass,
        .report_red_green = "{\"line\":\"pass · 01234567 · 1 check ok\",\"evidence\":[]}",
    };
    const usage_line = "\nUsage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
        "subtree: cost unknown (excludes summaries and keepwarm)";
    const done = try end_text(testing.allocator, &run, .{}, "the answer", false, .{});
    defer testing.allocator.free(done);
    try testing.expectEqualStrings(
        "[ymir_subagent completed] **subagent** (runId `yw_t`, exit 0)" ++
            usage_line ++ "\n\nResult: pass · 01234567 · 1 check ok\n\nthe answer",
        done,
    );
    // A review run without its verdict: the line comes under the head line.
    const unjudged = try end_text(testing.allocator, &run, .{}, "the answer", true, .{});
    defer testing.allocator.free(unjudged);
    try testing.expectEqualStrings("[ymir_subagent completed] **subagent** " ++
        "(runId `yw_t`, exit 0)\nNo verdict recorded: this review run ended without a " ++
        "kind=review entry, so its " ++
        "report is not an approval. Resume the reviewer to record its verdict: msg{" ++
        "to=\"yw_t\", text=\"record your verdict\"}. A verdict you record " ++
        "yourself must come from your own review of the diff; it shows as recorded by you." ++
        usage_line, unjudged[0..std.mem.find(u8, unjudged, "\n\nResult").?]);
    // A blocked report: the status and the next step come first.
    run.report = .blocked;
    run.report_red_green = "{\"line\":\"blocked · 01234567 · no key\",\"evidence\":[]}";
    const blocked = try end_text(testing.allocator, &run, .{}, "", false, .{});
    defer testing.allocator.free(blocked);
    const blocked_head = "\n\nStatus: blocked: reported_blocked\nNext: read its summary; " ++
        "remove what blocks it and resume it, or reassign the work\n";
    try testing.expectEqualStrings(
        "[ymir_subagent completed] **subagent** (runId `yw_t`, exit 0)" ++
            usage_line ++ blocked_head ++ "Result: blocked · 01234567 · no key\n\n",
        blocked,
    );
    try testing.expect(end_urgent(&run));
    run.report = .pass;
    try testing.expect(!end_urgent(&run));
}

test "subagents scheduler: a kept answer is cut at the limit, at the start of a UTF-8 character" {
    const answer = try testing.allocator.alloc(u8, ANSWER_KEPT_BYTES_MAX + 4);
    defer testing.allocator.free(answer);
    @memset(answer, 'a');
    try testing.expectEqual(ANSWER_KEPT_BYTES_MAX, answer_kept_len(answer));
    try testing.expectEqual(
        ANSWER_KEPT_BYTES_MAX,
        answer_kept_len(answer[0..ANSWER_KEPT_BYTES_MAX]),
    );
    // A 3-byte character across the limit is left out whole.
    @memcpy(answer[ANSWER_KEPT_BYTES_MAX - 1 ..][0..3], "\u{20ac}");
    try testing.expectEqual(ANSWER_KEPT_BYTES_MAX - 1, answer_kept_len(answer));
}

test "subagents scheduler: a step limit end notice names step_limit and not provider" {
    const run: Run = .{
        .id = "yw_step",
        .state = .failed,
        .cause = .step_limit,
        .@"error" = "the turn reached its step limit",
    };
    const event = child_end_event(testing.allocator, &run);
    const notice = try end_text_event(
        testing.allocator,
        &run,
        event,
        .{},
        "",
        false,
        .{},
    );
    defer testing.allocator.free(notice);
    try testing.expect(std.mem.find(u8, notice, "· cause step_limit") != null);
    try testing.expect(std.mem.find(u8, notice, "Status: failed: step_limit") != null);
    try testing.expect(std.mem.find(
        u8,
        notice,
        "Next: resume it to continue: " ++
            "subagent.handoff{id=\"yw_step\", restart=true, text=\"...\"}\n",
    ) != null);
    try testing.expect(std.mem.find(u8, notice, "provider") == null);
}

test "subagents scheduler: child end mail names cause and deterministic next step" {
    const Case = struct {
        cause: run_module.EndCause,
        state: run_module.State = .failed,
        next: ?[]const u8,
    };
    const read_err =
        "read its error; resume it once the cause is fixed, or do the task another way";
    const handoff_c = "subagent.handoff{id=\"yw_c\", restart=true, text=\"...\"}";
    const resume_c = "resume it: " ++ handoff_c;
    const cases = [_]Case{
        .{ .cause = .quota, .next = "wait for the quota reset, then " ++ resume_c },
        .{ .cause = .login, .next = "log in to the provider, then " ++ resume_c },
        .{ .cause = .overload, .next = resume_c },
        .{ .cause = .connection, .next = resume_c },
        .{ .cause = .provider, .next = resume_c },
        .{ .cause = .step_limit, .next = "resume it to continue: " ++ handoff_c },
        .{ .cause = .crash, .state = .died, .next = read_err },
        .{ .cause = .host_restart, .state = .died, .next = resume_c },
        .{ .cause = .context_limit, .next = "start a fresh subagent from brief_of{id}" },
        .{ .cause = .tool, .next = read_err },
        .{ .cause = .other, .next = read_err },
        .{ .cause = .start, .next = read_err },
        .{ .cause = .cancelled, .state = .cancelled, .next = null },
        .{
            .cause = .limit,
            .state = .cancelled,
            .next = "read the historical error; resume it if the task still applies",
        },
    };
    for (cases) |case| {
        var run: Run = .{
            .id = "yw_c",
            .state = case.state,
            .cause = case.cause,
            .@"error" = "boom",
        };
        if (case.cause == .overload) {
            run.retries.counts[@backingInt(run_module.EndCause.overload)] = 2;
        }
        const event = child_end_event(testing.allocator, &run);
        const notice = try end_text_event(
            testing.allocator,
            &run,
            event,
            .{},
            "",
            false,
            .{},
        );
        defer testing.allocator.free(notice);
        if (case.cause != .cancelled) {
            const want_cause = try std.fmt.allocPrint(
                testing.allocator,
                " · cause {t}",
                .{case.cause},
            );
            defer testing.allocator.free(want_cause);
            try testing.expect(std.mem.find(u8, notice, want_cause) != null);
        }
        if (case.next) |want| {
            const line = try std.fmt.allocPrint(testing.allocator, "\nNext: {s}\n", .{want});
            defer testing.allocator.free(line);
            try testing.expect(std.mem.find(u8, notice, line) != null);
        } else {
            try testing.expect(std.mem.find(u8, notice, "\nNext: ") == null);
        }
    }
}

test "subagents scheduler: gate_start inherits workflow_id for child and grandchild" {
    const gpa = testing.allocator;
    var test_db = try db_module.TestDb.init();
    defer test_db.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };

    const Noop = struct {
        fn spawn(_: *anyopaque, _: *const Run) void {}
        fn kill(_: *anyopaque, _: *const Run) void {}
        fn begin(_: *anyopaque, _: u32, _: *const Run) void {}
    };
    var dummy: u8 = 0;
    var scheduler = Scheduler.init(gpa, test_db.db, fake_clock.clock(), .{
        .runners = .{
            .context = &dummy,
            .vtable = &.{ .spawn = Noop.spawn, .kill = Noop.kill },
        },
        .preparer = .{ .context = &dummy, .begin_fn = Noop.begin },
    });
    defer scheduler.deinit();

    const MakeRun = struct {
        fn build(
            alloc: std.mem.Allocator,
            id: []const u8,
            parent: []const u8,
            role: run_module.Role,
            kind: run_module.TaskKind,
        ) !Run {
            var r: Run = .{ .role = role, .kind = kind };
            errdefer r.deinit(alloc);
            try r.set(alloc, "id", id);
            try r.set(alloc, "parent", parent);
            return r;
        }
    };

    const wf_idx = try scheduler.start(
        try MakeRun.build(gpa, "yw_wf_root", "sup:s_wf", .workflow, .code),
    );
    try testing.expectEqualStrings("", scheduler.actor.get(wf_idx).workflow_id);

    const child_idx = try scheduler.start(
        try MakeRun.build(gpa, "yw_wf_child", "yw_wf_root", .subagent, .code),
    );
    try testing.expectEqualStrings("yw_wf_root", scheduler.actor.get(child_idx).workflow_id);

    const grand_idx = try scheduler.start(
        try MakeRun.build(gpa, "yw_wf_grand", "yw_wf_child", .subagent, .review),
    );
    try testing.expectEqualStrings("yw_wf_root", scheduler.actor.get(grand_idx).workflow_id);

    const free_idx = try scheduler.start(
        try MakeRun.build(gpa, "yw_free", "sup:s_wf", .subagent, .docs),
    );
    try testing.expectEqualStrings("", scheduler.actor.get(free_idx).workflow_id);
}
