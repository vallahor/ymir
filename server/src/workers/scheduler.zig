//! The scheduler runs what the actor decides. It feeds one message at a time to
//! `Actor.receive` and runs each effect: it writes the run row, starts and ends runners,
//! starts worktree preparation off the request path, and tells a parent that a run ended.
//!
//! The end notice has one hold point, here and not in the agent: `NoticeHook` may hold a
//! notice (a risk review reads the run first); the parent hears nothing until `release`.
//! A waiting run has no process: when its wait ends, the actor queues it and the scheduler
//! starts a new runner from the run's session.
//!
//! Every outside effect goes through an interface given to `init`, so tests pass fakes.

const Scheduler = @This();

const std = @import("std");
const assert = std.debug.assert;
const clock_module = @import("../clock.zig");
const run_module = @import("run.zig");
const actor_module = @import("actor.zig");
const db_module = @import("db.zig");
const limit_module = @import("limit.zig");
const limits_module = @import("limits.zig");
const cleanup_module = @import("cleanup.zig");
const protocol = @import("../wire/protocol.zig");
const sources = @import("../search/sources.zig");
const risk_review = @import("risk_review.zig");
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
const workflow_journal = @import("../workflow/journal.zig");
const workflow_runtime = @import("../workflow/runtime.zig");
const workflow_cleanup = @import("../workflow/cleanup.zig");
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
/// Runs whose end notice the hook holds.
held: std.ArrayList(u32) = .empty,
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
/// Active yielded inline stages keyed by workflow run id. Owned by `gpa`.
inline_stages: std.ArrayList(ActiveInlineStage) = .empty,
/// Solo actor bindings for `inline_background` workflows. Owned by `gpa`.
inline_solo_actors: std.ArrayList(InlineSoloBinding) = .empty,

pub const ActiveInlineStage = struct {
    workflow_id: []u8,
    stage: workflow_runtime.InlineStage,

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

/// The hold point of the end notice.
pub const NoticeHook = struct {
    pub const Decision = enum { send, hold };

    context: *anyopaque,
    decide_fn: *const fn (context: *anyopaque, run: *const Run) Decision,

    fn decide(hook: NoticeHook, run: *const Run) Decision {
        return hook.decide_fn(hook.context, run);
    }

    /// No hook: every notice goes at once.
    pub const none: ?NoticeHook = null;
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

/// Maximum automatic failover rotations for a single worker run.
pub const FAILOVER_ROTATIONS_MAX: u8 = 8;

/// Optional resolver returning a workflow's high-level routing intent for a worker run.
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
    /// Optional default batch for workers without a workflow routing intent.
    default_batch: []const u8 = "",
    /// Optional per-run workflow routing intent resolver (clamped by `policy.safety_cap`).
    routing_intent: ?RoutingIntentResolver = null,
    /// Maximum automatic model/effort rotations for one worker run.
    max_rotations: u8 = FAILOVER_ROTATIONS_MAX,
};

pub const Options = struct {
    config: actor_module.Config = .{},
    runners: Runners,
    preparer: Preparer,
    notice: ?NoticeHook = null,
    ring: ?Ring = null,
    /// Told after a row write of a run, also a failed one, that changes what the update shows
    /// (`actor.Shown`): the run changed in memory. A write that changes nothing it shows (the
    /// parent heard of the end) sends no second update.
    updated: ?UpdateSink = null,
    /// The limit plugins. Null: there is none, and nothing stops for usage.
    limit: ?limit_module.Hook = null,
    /// The host holds this reservation until the last cleanup job returns.
    cleaner: ?*const cleanup_module.Cleaner = null,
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

/// The most bytes the usage arena keeps between two usage events.
const USAGE_ARENA_KEPT_BYTES_MAX = 1 << 20;
/// The bytes of an answer that a run keeps in memory while its write fails: a longer answer
/// keeps its first bytes. The same limit as a report the search index takes.
const ANSWER_KEPT_BYTES_MAX = sources.REPORT_BYTES_MAX;

/// The head of the mail that tells a parent a limit decision or a failed limit call.
pub const LIMIT_PREFIX = "[ymir limit] ";

/// What a parent reads when review run `{s}` ended without its verdict: its report is not
/// an approval.
pub const NO_VERDICT_TEXT = "No verdict recorded: this review run ended without a " ++
    "kind=review entry, so its report is not an approval. Resume the reviewer to record its " ++
    "verdict: tools.worker{{action=\"resume\", id=\"{s}\", text=\"record your verdict\"}}. " ++
    "A verdict you record yourself must come from your own review of the diff; it shows as " ++
    "recorded by you.";

/// Records `merge_pending` in the branch ledger when an ended run is ahead of its base.
fn record_branch_end(scheduler: *Scheduler, index: u32) void {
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
        std.log.warn("workers: branch ledger record for {s} failed: {t}", .{ run.id, err });
    };
}

/// Files a branch verdict when a review run (`kind == .review` with `of=ID`) ends via
/// `done{status="pass"|"issues", summary=S}` without calling `review{}`.
fn record_review_verdict(scheduler: *Scheduler, index: u32) void {
    const run = scheduler.actor.get(index);
    if (run.of.len == 0) return;
    if (run.kind != .review) return;
    if (run.state != .done) return;
    const verdict: branch_ledger.Verdict = switch (run.report) {
        .pass => .approve,
        .issues => .changes,
        .none, .blocked => return,
    };
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const existing = (branch_ledger.get(scheduler.db, arena, run.of) catch |err| {
        std.log.warn("workers: branch row for {s} was not read: {t}", .{ run.of, err });
        return;
    }) orelse return;
    if (existing.verdict != null and std.mem.eql(u8, existing.verdict_run, run.id)) return;
    if (branch_ledger.latest_verdict_by(scheduler.db, run.of, run.id) catch null != null) return;
    const summary = review_summary(scheduler.db, arena, run);
    const now = if (run.ended_ms != 0) run.ended_ms else scheduler.clock.wall_ms();
    _ = branch_ledger.set_verdict_at(
        scheduler.db,
        run.of,
        verdict,
        run.id,
        summary,
        now,
    ) catch |err| {
        std.log.warn("workers: branch verdict for {s} by {s} failed: {t}", .{
            run.of, run.id, err,
        });
    };
}

fn review_summary(db: db_module.Db, arena: std.mem.Allocator, run: *const Run) []const u8 {
    const raw_opt = db_module.result_get(db, arena, run) catch |err| {
        std.log.warn("workers: result of {s} was not read: {t}", .{ run.id, err });
        return run.result;
    };
    if (raw_opt) |raw| {
        const Fields = struct { summary: []const u8 = "" };
        if (std.json.parseFromSliceLeaky(Fields, arena, raw, .{
            .ignore_unknown_fields = true,
        })) |parsed| {
            if (std.mem.trim(u8, parsed.summary, " \t\r\n").len > 0) return parsed.summary;
        } else |_| {}
    }
    return run.result;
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
    const review = try risk_review.notice_of(arena.allocator(), run);
    return end_text_event(gpa, run, event, subtree, answer, review.text, unjudged, config);
}

fn end_text_event(
    gpa: std.mem.Allocator,
    run: *const Run,
    event: db_module.ChildEnd,
    subtree: run_module.Usage,
    answer: []const u8,
    review: []const u8,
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
        review,
        evidence,
        unjudged,
        config,
    ) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const CauseNext = union(enum) {
    none,
    text: []const u8,
    resume_id,
};

const CAUSE_NEXT = std.EnumArray(run_module.EndCause, CauseNext).init(.{
    .none = .none,
    .done = .none,
    .quota = .{ .text = "wait for the quota reset, then worker resume" },
    .login = .{ .text = "log in to the provider, then worker resume" },
    .overload = .resume_id,
    .connection = .resume_id,
    .provider = .resume_id,
    .step_limit = .{ .text = "resume it to continue (worker resume)" },
    .crash = .{
        .text = "read its error; resume it once the cause is fixed, or do the task another way",
    },
    .host_restart = .resume_id,
    .context_limit = .{ .text = "start a fresh worker from brief_of{id}" },
    .tool = .{
        .text = "read its error; resume it once the cause is fixed, or do the task another way",
    },
    .other = .{
        .text = "read its error; resume it once the cause is fixed, or do the task another way",
    },
    .start = .{
        .text = "read its error; resume it once the cause is fixed, or do the task another way",
    },
    .cancelled = .none,
    .limit = .{ .text = "read the historical error; resume it if the task still applies" },
    .no_report = .{ .text = "resume it and ask it to end with done{}" },
});

fn end_text_write(
    w: *std.Io.Writer,
    run: *const Run,
    event: db_module.ChildEnd,
    subtree: run_module.Usage,
    answer: []const u8,
    review: []const u8,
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
        "[ymir_worker {s}] **{t}** (runId `{s}`, exit {d})",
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
        .temporary => try w.writeAll("\n\nIt was temporary: not restarted."),
        .transient => try w.print(
            "\n\nIt crashed again after {d} automatic restart(s) (at most {d} in {d} min): it " ++
                "stays down. Resume it (worker resume) once what kills it is fixed, or do its " ++
                "task another way.",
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
    // parent can do; then report{}'s result and its risk review.
    const status = Status.status_of(run, .{});
    var lines = false;
    if (status.phase != .done) {
        try w.writeAll("\n\nStatus: ");
        try Status.write_text(w, run, status);
        if (status.phase == .failed) {
            switch (CAUSE_NEXT.get(run.cause)) {
                .none => {},
                .text => |next| try w.print("\nNext: {s}", .{next}),
                .resume_id => try w.print(
                    "\nNext: resume it: worker{{action=\"resume\", id=\"{s}\"}}",
                    .{run.id},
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
    if (review.len != 0) {
        try w.writeAll(if (lines) "\n" else "\n\n");
        try w.writeAll(review);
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

/// The parent must act on this end: the run did not end well, ended without its report, is
/// blocked, or its branch moved after its risk review.
fn end_urgent(gpa: std.mem.Allocator, run: *const Run) error{OutOfMemory}!bool {
    const status = Status.status_of(run, .{});
    if (run.state != .done or status.reason == .no_report or status.phase == .blocked) return true;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return risk_review.moved_of(arena.allocator(), run);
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
    return gpa.print("[ymir_worker no_report] **{t}** (runId `{s}`){s}{s}\n\nStatus: queued: " ++
        "report_nudge\n" ++
        "Its turn ended without report{{}}; the host asked it once to call report{{}}. Next: " ++
        "wait for its end (it comes next), or steer or cancel it.\n\nLast text:\n{s}", .{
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
        "[ymir down] {s} ({t}) ended: {t}",
        .{ run.id, run.role, run.state },
    );
    return gpa.print(
        "[ymir down] {s} ({t}) ended: {t} — {s}",
        .{ run.id, run.role, run.state, run.@"error" },
    );
}

/// The error of a running row that no entry held when the scheduler adopted it: no process
/// of this host runs it, so its agent is gone.
pub const LOST = "no scheduler held it (its record was lost); its agent is gone";

/// How often the live rows are compared with the run table in memory: the tree check interval.
pub const ADOPT_CHECK_MS: i64 = cleanup_module.CHECK_MS;

/// The named points between two writes where a test injects a failure (a crash).
/// `told_write`: the told mark fails as an ordinary row write.
pub const FailPoint = enum { notice_before_told, told_write };

/// The fail points: a no-op outside tests.
pub const fail_points = struct {
    pub var armed: ?FailPoint = null;

    fn check(comptime point: FailPoint) error{Injected}!void {
        if (!@import("builtin").is_test) return;
        if (armed == point) {
            armed = null;
            return error.Injected;
        }
    }
};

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
    scheduler.save_unsaved(.all);
    for (scheduler.actor.entries.items) |entry| {
        if (!entry.unsaved and entry.answer_unsaved == null) continue;
        const what = if (entry.answer_unsaved != null)
            "its last change and its answer are"
        else
            "its last change is";
        std.log.warn(
            "workers: run {s} did not reach project.db before the close: {s} lost",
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
    scheduler.held.deinit(scheduler.gpa);
    scheduler.* = undefined;
}

pub const Error = actor_module.Error || db_module.Error || error{ LimitRefused, Injected, CleanupBusy };

pub const CLEANUP_BUSY = "a cleanup check is at work on it; retry in a moment";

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

/// The cleanup check of run `index` ended: a resume that waited for it goes now.
pub fn resume_release(scheduler: *Scheduler, index: u32) void {
    const position = for (scheduler.resumes_held.items, 0..) |held, i| {
        if (held.run == index) break i;
    } else return;
    const held = scheduler.resumes_held.swapRemove(position);
    defer scheduler.gpa.free(held.text);
    scheduler.send(.{ .@"resume" = .{ .run = index, .text = held.text } }) catch |err|
        std.log.warn("workers: the held resume of run {d} did not go: {t}", .{ index, err });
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
        scheduler.save_unsaved(.due);
        scheduler.adopt_due();
        scheduler.check_typed_waits();
        try scheduler.long_samples();
    }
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

/// Writes again each run whose last row write or answer write failed, and each running run
/// whose change waits for its save interval (`scope`). A write that fails again keeps the
/// mark and the answer (and logs nothing more): the next tick tries again.
fn save_unsaved(scheduler: *Scheduler, scope: SaveScope) void {
    const now_ms = scheduler.clock.wall_ms();
    for (0..scheduler.actor.entries.items.len) |i| {
        const entry = &scheduler.actor.entries.items[i];
        const waits = entry.dirty and switch (scope) {
            .due => !save_waits(entry, now_ms),
            .all => true,
        };
        if (!entry.unsaved and entry.answer_unsaved == null and !waits) continue;
        scheduler.persist(@intCast(i)) catch continue;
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
            std.log.warn("workers: failover check for run {d} failed: {t}", .{ index, err });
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
        std.log.warn("workers: the end of run {d} was not fully taken: {t}", .{ index, err });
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
            std.log.warn("workers: an effect of the end of run {d} failed: {t}", .{ index, err });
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
    const written = if (entry.unsaved) false else if (db_module.run_answer_put(
        scheduler.db,
        entry.run.id,
        answer,
    )) |_| true else |err| written: {
        if (!logged) std.log.warn(
            "workers: the answer of run {s} did not reach project.db: {t}; it is written again " ++
                "on a later tick",
            .{ entry.run.id, err },
        );
        break :written false;
    };
    // A kept older answer must not overwrite the newer one.
    if (entry.answer_unsaved) |old| gpa.free(old);
    entry.answer_unsaved = null;
    if (written) return;
    entry.answer_unsaved = gpa.dupe(u8, answer[0..answer_kept_len(answer)]) catch |err| {
        std.log.warn("workers: the answer of run {s} is lost: {t}", .{ entry.run.id, err });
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
        std.log.warn("workers: the answer of run {d} was not read: {t}", .{ index, err });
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
pub fn start(scheduler: *Scheduler, run: Run) Error!u32 {
    var gated = run;
    // A reviewer is a read-only leaf: the run under review keeps its review at any level.
    const level = scheduler.actor.level_under(run.parent);
    if (run.role != .reviewer and level > actor_module.NEST_MAX) {
        const text = std.mem.print(
            &scheduler.refused_buffer,
            "workers nest at most {d} levels: {s} is at level {d}",
            .{ actor_module.NEST_MAX, run.parent, level - 1 },
        ) catch scheduler.refused_buffer[0..0];
        scheduler.refused_len = @intCast(text.len);
        gated.deinit(scheduler.gpa);
        return error.LimitRefused;
    }
    if (gated.role == .workflow and gated.workflow_name.len > 0) {
        if (try scheduler.has_live_workflow_name(gated.workflow_name)) {
            const text = std.mem.print(
                &scheduler.refused_buffer,
                "workflow name \"{s}\" is already live",
                .{gated.workflow_name},
            ) catch scheduler.refused_buffer[0..0];
            scheduler.refused_len = @intCast(text.len);
            gated.deinit(scheduler.gpa);
            return error.LimitRefused;
        }
    }
    scheduler.start_gate(&gated) catch |err| {
        gated.deinit(scheduler.gpa);
        return err;
    };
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
                    "workers: the start failure of run {d} was not sent: {t}",
                    .{ index, send_err },
                );
        }
        return err;
    };
    assert(index < scheduler.actor.entries.items.len);
    const added = scheduler.actor.get(index);
    const at = scheduler.clock.wall_ms();
    db_module.event_add(scheduler.db, at, added.id, .start, added.task) catch |err|
        std.log.warn("workers: the start event of {s} was not written: {t}", .{ added.id, err });
    return index;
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

/// Reads the user's limits (kv `limits`: Settings > Workers) and active tree limits (kv `trees`)
/// before the slots are filled, so a change holds at the next tick without a restart. A read
/// that fails keeps the limits that held.
fn limits_step(scheduler: *Scheduler) void {
    var buffer: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const value = limits_module.read(scheduler.db, fixed.allocator()) catch |err| {
        std.log.warn("workers: the limits were not read: {t}", .{err});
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
        std.log.warn("workers: the tree limits were not read: {t}", .{err});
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
        std.log.warn("workers: the tree limits step failed: {t}", .{err});
        next_arena.deinit();
        return;
    };
    scheduler.trees_arena.deinit();
    scheduler.trees_arena = next_arena;
    scheduler.actor.config.trees = slots;
}

fn open_planner_for_limits(arena: std.mem.Allocator, root: []const u8) ?Db {
    const file = std.fs.path.join(arena, &.{ root, "planner.db" }) catch |err| {
        std.log.warn("workers: planner.db path failed for tree limits: {t}", .{err});
        return null;
    };
    const path = arena.dupeSentinel(u8, file, 0) catch |err| {
        std.log.warn("workers: planner.db path alloc failed for tree limits: {t}", .{err});
        return null;
    };
    var refusal: store.Refusal = .{};
    return store.open(.planner, path, .read_only, &refusal) catch |err| switch (err) {
        error.CantOpen => null,
        else => {
            std.log.warn("workers: planner.db did not open for tree limits: {t}", .{err});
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
                "workers: {s} save of {s} failed: {t}",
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
            if (save_now != index and save_waits(entry, scheduler.clock.wall_ms())) {
                // A tick writes it when the interval passes; a change of state writes it now.
                entry.dirty = true;
                if (scheduler.options.updated) |sink| scheduler.publish_change(sink, index);
                return;
            }
            try scheduler.persist(index);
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
            // A worker runner reads its row from project.db at startup. Flush any deferred or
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
            scheduler.end_event(index);
            scheduler.record_branch_end(index);
            scheduler.record_review_verdict(index);
            // First: every end lets its claims go, so the next in line gets them.
            try scheduler.release_claims(index);
            const decision: NoticeHook.Decision = if (scheduler.options.notice) |hook| hook.decide(
                scheduler.actor.get(index),
            ) else .send;
            switch (decision) {
                .send => try scheduler.tell(index),
                .hold => try scheduler.held.append(scheduler.gpa, index),
            }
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
/// that another run starts is `worker_start`. A `stop` at a start is a `refuse`.
fn start_gate(scheduler: *Scheduler, run: *Run) Error!void {
    const hook = scheduler.options.limit orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const by_session = std.mem.startsWith(u8, run.parent, actor_module.SESSION_PREFIX);
    const kind: limit_module.RequestKind = if (by_session) .run_start else .worker_start;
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
        .worker = run.name,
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
        .worker = run.name,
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
            "workers: run {s} ({t}) did not reach project.db: {t}; it is written again on a " ++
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
            std.log.warn("workers: the call {d} of {s} was not read: {t}", .{ call, run.id, err });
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
        std.log.warn("workers: the status event of {s} was not written: {t}", .{ run.id, err });
    };
}

const STATUS_EVENT_BYTES_MAX = 256;

/// Records the end of run `index`: its state's name, with its error, or its result when it
/// ended done.
fn end_event(scheduler: *Scheduler, index: u32) void {
    const run = scheduler.actor.get(index);
    const kind: db_module.EventKind = switch (run.state) {
        .done => .done,
        .failed => .failed,
        .cancelled => .cancelled,
        .died => .died,
        .queued, .running, .sleeping => return,
    };
    const text = if (run.state == .done) run.result else run.@"error";
    db_module.event_add(scheduler.db, scheduler.clock.wall_ms(), run.id, kind, text) catch |err|
        std.log.warn("workers: the end event of {s} was not written: {t}", .{ run.id, err });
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
            std.log.warn("workers: planner.db did not open for {s}: {t}", .{ run.id, err });
            return .{};
        },
    };
    defer db.close();
    var facts: PlanFacts = .{};
    facts.progress = progress.terminal_text(arena, db, run) catch |err| text: {
        std.log.warn("workers: the plan progress of {s} was not read: {t}", .{ run.id, err });
        break :text "";
    };
    if (run.role == .reviewer or run.of.len > 0) {
        const verdict = planner.review_verdict(db, run.id) catch |err| verdict: {
            std.log.warn("workers: the verdict of {s} was not read: {t}", .{ run.id, err });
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
                std.log.warn("workers: branch verdict for {s} was not read: {t}", .{ run.of, err });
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

/// Sends the end notice of `index` to its parent as mail from `ymir`, a down notice to
/// each run that monitors it, rings them, and feeds `told` back to the actor.
fn tell(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    // The parent is a run id or `sup:<session>`: the session's own workers report to it.
    // Past a parent that failed or died, the nearest live ancestor hears it.
    const recipient = scheduler.actor.report_to(index);
    // An answer that cannot be read does not stop the notice: it then has the result line.
    const stored = scheduler.answer_read(gpa, index) catch |err| stored: {
        std.log.warn("workers: the answer of run {s} was not read: {t}", .{ run.id, err });
        break :stored null;
    };
    const answer = stored orelse try gpa.dupe(u8, "");
    defer gpa.free(answer);
    var progress_arena: std.heap.ArenaAllocator = .init(gpa);
    defer progress_arena.deinit();
    const facts = scheduler.plan_facts(progress_arena.allocator(), run);
    const snapshot = facts.progress;
    const prose = if (answer.len != 0) answer else run.result;
    const review = try risk_review.notice_of(progress_arena.allocator(), run);
    var event = child_end_event(progress_arena.allocator(), run);
    event.verdict = review.verdict orelse facts.verdict;
    const text = try end_text_event(
        gpa,
        run,
        event,
        scheduler.actor.subtree_usage(index),
        if (snapshot.len == 0) prose else try std.mem.concat(
            progress_arena.allocator(),
            u8,
            &.{ snapshot, "\n\n", prose },
        ),
        review.text,
        facts.unjudged,
        scheduler.actor.config,
    );
    defer gpa.free(text);
    const now = scheduler.clock.wall_ms();
    // A consultant's answer is its caller's tool result: the notice is read history, and
    // the ring still ends the caller's wait. A risk reviewer's answer is its parent's
    // verdict, which goes in the parent's own end notice.
    const read = run.role == .consultant or risk_review.is_reviewer(run);
    const urgent = !read and try end_urgent(gpa, run);
    const watchers = try db_module.monitors_of(scheduler.db, gpa, run.id);
    defer {
        for (watchers) |watcher| gpa.free(watcher);
        gpa.free(watchers);
    }
    const down = if (watchers.len != 0) try down_text(gpa, run) else "";
    defer if (watchers.len != 0) gpa.free(down);
    // The notices and the told mark go in one transaction: a crash between the mail and
    // the mark rolls the mail back, and the restart sends the notice once. A run that a
    // restart holds again while its row is not told (`held_on_load`) needs the mark: when
    // it does not write, the notice rolls back too and `release` holds it for a later try,
    // so no restart sends it a second time. For any other run a restart never sends the
    // notice again: a mark that does not write does not stop it, and the run row with
    // `told` is written again with the run's other unsaved changes.
    const mark_needed = db_module.held_on_load(run);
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
        _ = try db_module.mail_send(scheduler.db, notice, now);
        for (watchers) |watcher| {
            _ = try db_module.mail_send(scheduler.db, .{
                .event_kind = .notice,
                .sender = db_module.SENDER_YMIR,
                .recipient = watcher,
                .text = down,
            }, now);
        }
        try fail_points.check(.notice_before_told);
        told_mark(scheduler.db, run.id) catch |err| {
            const warning = "workers: the told mark of run {s} did not reach project.db: {t}";
            std.log.warn(warning, .{ run.id, err });
            if (mark_needed) return err;
        };
        try scheduler.db.commit();
    }
    // The rings follow the commit: a ring before the rows is a lost wake.
    if (scheduler.options.ring) |r| {
        r.ring(recipient);
        for (watchers) |watcher| r.ring(watcher);
    }
    scheduler.send_end(.{ .told = .{ .run = index } });
}

/// The told mark of run `id` on its row (the `told_write` fail point fails it).
fn told_mark(db: db_module.Db, id: []const u8) (db_module.Error || error{Injected})!void {
    try fail_points.check(.told_write);
    try db_module.run_told_mark(db, id);
}

/// Tells the parent of `index` that it drifts past twice a focus limit, as urgent mail from
/// `ymir`, and rings it. `text` names the signal and the task.
fn tell_drift(scheduler: *Scheduler, index: u32, text: []const u8) Error!void {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    const notice = try gpa.print("[ymir focus] worker {s} drifts ({t}, past its threshold " ++
        "twice): {s} Read its activity (worker activity id={s}), then steer it back to one " ++
        "concrete deliverable and check, or one bounded finding for read-only work. Do not " ++
        "force edits or cancel solely on this heuristic.", .{ run.id, run.drift, text, run.id });
    defer gpa.free(notice);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .sender = db_module.SENDER_YMIR,
        .recipient = run.parent,
        .text = notice,
        .urgent = true,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring(run.parent);
}

/// Tells the parent of `index` that it said nothing for `STALL_MS` while no tool ran, as
/// urgent mail from `ymir`, and rings it.
fn tell_stall(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    const notice = try gpa.print("[ymir] worker {s} has said nothing for {d} min while no " ++
        "tool runs (stalled): check on it (worker status), steer or cancel it.", .{
        run.id,
        @divExact(Actor.STALL_MS, std.time.ms_per_min),
    });
    defer gpa.free(notice);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .sender = db_module.SENDER_YMIR,
        .recipient = run.parent,
        .text = notice,
        .urgent = true,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring(run.parent);
}

/// Tells the parent of `index` that the checks of its long running call showed no progress for
/// `LONG_QUIET_MS`, with the evidence, as urgent mail from `ymir` (as `tell_stall`).
fn tell_long(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const now_ms = scheduler.clock.wall_ms();
    const notice = try scheduler.actor.long_notice_text(gpa, index, now_ms);
    defer gpa.free(notice);
    const run = scheduler.actor.get(index);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .sender = db_module.SENDER_YMIR,
        .recipient = run.parent,
        .text = notice,
        .urgent = true,
    }, now_ms);
    if (scheduler.options.ring) |r| r.ring(run.parent);
}

/// Sends the nudge notice of `index` to its parent as mail from `ymir` and rings it. Not
/// urgent: the nudged turn may settle it.
fn tell_nudge(scheduler: *Scheduler, index: u32) Error!void {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    const answer = (try scheduler.answer_read(gpa, index)) orelse try gpa.dupe(u8, "");
    defer gpa.free(answer);
    const trimmed = std.mem.trim(u8, answer, " \t\r\n");
    const text = try nudge_text(gpa, run, if (trimmed.len != 0) trimmed else "(no answer text)");
    defer gpa.free(text);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .notice,
        .notice_run = run.id,
        .sender = db_module.SENDER_YMIR,
        .recipient = run.parent,
        .text = text,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring(run.parent);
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
    const name = if (run.name.len > 0) run.name else "worker";
    const text = try scheduler.gpa.print(
        "{s} ({s}): idle {d} min, 0 running children",
        .{ name, run.id, minutes },
    );
    defer scheduler.gpa.free(text);
    _ = try db_module.mail_send(scheduler.db, .{
        .event_kind = .notice,
        .priority = .first,
        .sender = db_module.SENDER_YMIR,
        .recipient = run.parent,
        .text = text,
    }, scheduler.clock.wall_ms());
    entry.idle_notice_sent = true;
    if (scheduler.options.ring) |ring| ring.ring(run.parent);
}

/// Sends a notice the hook held. False when it is not held. A notice that did not go
/// stays held: the next step tries again.
pub fn release(scheduler: *Scheduler, index: u32) Error!bool {
    for (scheduler.held.items, 0..) |held, i| {
        if (held != index) continue;
        _ = scheduler.held.orderedRemove(i);
        scheduler.tell(index) catch |err| {
            scheduler.held.insertAssumeCapacity(i, index);
            return err;
        };
        return true;
    }
    return false;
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
            .children => if (run.wait_any_child) 0 else continue,
            .reply => std.fmt.parseInt(i64, run.wait_arg, 10) catch continue,
            .none, .worker, .timer, .typed, .paused, .limit => continue,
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
            "workers: saved wait of run {d} was not checked: {t}",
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

/// Every `ADOPT_CHECK_MS`: adopts the live rows that no entry holds.
fn adopt_due(scheduler: *Scheduler) void {
    const now = scheduler.clock.wall_ms();
    if (now < scheduler.adopt_at_ms) return;
    scheduler.adopt_at_ms = now + ADOPT_CHECK_MS;
    if (scheduler.adopt()) |_| {} else |err| std.log.warn(
        "workers: the live rows were not adopted: {t}",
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

/// A worker reads its committed picks before the next request. There is no process restart.
pub fn change_model(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    id: []const u8,
    change: ModelChange,
) Error![]const u8 {
    // The user (a client's worker picker) may change any worker, as in the reference
    // (src/worker_host/set_model.odin:114, user_set_model).
    const person = std.mem.eql(u8, sender, cleanup_module.PERSON);
    if (!person and !try scheduler.commands(arena, sender, id))
        return "only the parent or a supervisor of the worker can change its model or effort";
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
        return "only the parent or a supervisor of the worker can rename it";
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
    if (id.len == 0) return "give needs id";
    if (to.len == 0) return "give needs to";
    if (std.mem.eql(u8, id, to)) return arena.print("cannot give {s} to itself", .{id});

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
        if (!try row.step()) return arena.print("no such run {s}", .{id});
        x_parent = try arena.dupe(u8, row.column_text(0));
        x_state = std.meta.stringToEnum(run_module.State, row.column_text(1)) orelse
            return error.BadRow;
        x_session = try arena.dupe(u8, row.column_text(2));
        x_data = try arena.dupe(u8, row.column_text(3));
    }
    if (!std.mem.eql(u8, x_parent, sender)) {
        return arena.print("only the current parent of {s} can give it away", .{id});
    }

    var o_state: run_module.State = .queued;
    var o_session: []const u8 = "";
    {
        var row = try scheduler.db.prepare("SELECT state, session FROM run WHERE id = ?1");
        defer row.finalize();
        try row.bind_text(1, to);
        if (!try row.step()) return arena.print("no such target run {s}", .{to});
        o_state = std.meta.stringToEnum(run_module.State, row.column_text(0)) orelse
            return error.BadRow;
        o_session = try arena.dupe(u8, row.column_text(1));
    }
    if (!o_state.live()) {
        return arena.print("target {s} is not live ({t})", .{ to, o_state });
    }
    if (x_session.len == 0) x_session = try scheduler.session_of_db(arena, id);
    if (o_session.len == 0) o_session = try scheduler.session_of_db(arena, to);
    if (x_session.len == 0 or o_session.len == 0 or !std.mem.eql(u8, x_session, o_session)) {
        return arena.print("{s} is not in the same session tree as {s}", .{ to, id });
    }

    // Walk `to`'s ancestors to prevent a cycle (`to` must not be a descendant of `id`).
    var cur: []const u8 = to;
    for (0..actor_module.DEPTH_MAX) |_| {
        if (std.mem.eql(u8, cur, id)) {
            return arena.print("cannot give {s} to its own descendant {s}", .{ id, to });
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
        "{s} gave you ownership of {s} ({t}). You are now its parent: you can resume, " ++
            "steer, cancel, wait on, or message it.",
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
                "{s} has {d} turns and {d} commits ahead of base; pass force=true and a " ++
                    "non-empty reason=\"...\" to cancel " ++
                    "(worker{{action=\"cancel\", id=\"{s}\", force=true, reason=\"...\"}})",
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
    const tip_raw = try risk_review.git(arena, io, dir, &.{ "rev-parse", "--verify", rev_arg });
    const tip = if (tip_raw) |raw| std.mem.trim(u8, raw, " \t\r\n") else "";
    if (run.wt_base.len > 0) {
        const range = try arena.print("{s}..{s}", .{ run.wt_base, target });
        if (try risk_review.git(arena, io, dir, &.{ "rev-list", "--count", range })) |raw| {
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
        "\"{s}\" is a credential slot label, not a provider; use {s}/{s}",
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
        next.thinking_from = .worker_start;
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
        std.log.warn("workers: list_slots for {s} failed: {t}", .{ provider, err });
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
            std.log.warn("workers: report_limit for {s} failed: {t}", .{ slot.id, err });
            continue;
        };
        reported += 1;
    }
    if (reported == 0 and batch.len > 0) {
        for (slots) |slot| {
            if (!slot.enabled) continue;
            pool.report_limit(slot.id, limit_kind, until_ms, now_ms, err_text) catch |err| {
                std.log.warn("workers: report_limit for {s} failed: {t}", .{ slot.id, err });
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
        std.log.warn("workers: credential_pool.resolve_routing failed: {t}", .{err});
        return .none;
    };
    defer routing.deinit(scheduler.gpa);

    switch (routing.selection) {
        .selected => |*route| {
            cfg.pool.release(route.slot.id) catch |err| {
                std.log.warn("workers: pool release after route pick failed: {t}", .{err});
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
    _ = try scheduler.adopt();
    return scheduler.actor.find(id);
}

/// Explicit resume also finds failed shared-tree runs and runs with a retained checkout.
/// A tick does not adopt these rows or start them on its own.
pub fn find_for_resume(scheduler: *Scheduler, id: []const u8) Error!?u32 {
    if (try scheduler.find_or_adopt(id)) |index| return index;
    var row = try scheduler.db.prepare(
        "SELECT data FROM run WHERE id = ?1 AND state IN ('done','failed','cancelled','died') " ++
            "AND json_extract(data, '$.cleanup') <> 'deleted' " ++
            "AND ((state = 'failed' AND json_extract(data, '$.worktree') = 0) OR " ++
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
        "SELECT 1 FROM run WHERE state IN ('queued', 'running', 'sleeping') " ++
            "AND json_extract(data, '$.role') = 'workflow' " ++
            "AND json_extract(data, '$.workflow_name') = ?1 LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return try stmt.step();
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

fn set_inline_stage(
    scheduler: *Scheduler,
    workflow_id: []const u8,
    stage: workflow_runtime.InlineStage,
) error{OutOfMemory}!void {
    const gpa = scheduler.gpa;
    const cloned = try clone_inline_stage(gpa, stage);
    for (scheduler.inline_stages.items) |*item| {
        if (std.mem.eql(u8, item.workflow_id, workflow_id)) {
            item.stage.deinit(gpa);
            item.stage = cloned;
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
    });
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
        "[ymir inline_stage] workflow `{s}` step {d} ({t})\n\n{s}",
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
        .role = .worker,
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
fn run_workflow(scheduler: *Scheduler, index: u32) void {
    const gpa = scheduler.gpa;
    const exec_mode = scheduler.actor.get(index).exec_mode;
    const owner = gpa.dupe(u8, scheduler.actor.get(index).id) catch return;
    defer gpa.free(owner);
    const parent = gpa.dupe(u8, scheduler.actor.get(index).parent) catch return;
    defer gpa.free(parent);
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

    const Ctx = struct {
        scheduler: *Scheduler,
        owner: []const u8,
        parent: []const u8,
        cwd: []const u8,
        policy: []const u8,
        skills: []const u8,
        model: []const u8,

        const MapError = Error || branch_ledger.Error || handoff_module.CollectError;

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
            const owned = try run.clone(self.scheduler.gpa);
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
            var coord: Coordinator = .{
                .db = self.scheduler.db,
                .planner_db = self.scheduler.db,
                .io = self.scheduler.options.io,
                .control = .{
                    .context = self,
                    .request_fn = direct_request,
                    .start_model_fn = workflow_model,
                },
                .clock = self.scheduler.clock,
                .caller = .{
                    .id = self.owner,
                    .session = "",
                    .cwd = self.cwd,
                    .policy = self.policy,
                    .skills = self.skills,
                    .role = .workflow,
                },
                .seed = 0,
            };
            const res = try coord.start_child_json(arena, spec.args_json, spec.request_id);
            if (res.failed) return .{ .refused = res.text };
            return .{ .ok = try arena.dupe(u8, spec.id) };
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
                const lane = (branch_ledger.latest_lane_by(
                    self.scheduler.db,
                    arena,
                    r.id,
                ) catch |e| return map_err(e)) orelse break :blk null;
                break :blk branch_ledger.latest_verdict_by(
                    self.scheduler.db,
                    lane,
                    r.id,
                ) catch |e| return map_err(e);
            };

            return .{
                .id = try arena.dupe(u8, r.id),
                .state = r.state,
                .result = try arena.dupe(u8, r.result),
                .@"error" = try arena.dupe(u8, r.@"error"),
                .status = r.report,
                .branch = try arena.dupe(u8, branch_src),
                .head = try arena.dupe(u8, head_src),
                .verdict = verdict,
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
                    "ORDER BY id DESC LIMIT 1",
            ) catch |e| return map_err(e);
            defer stmt.finalize();
            stmt.bind_text(1, self.owner) catch |e| return map_err(e);
            stmt.bind_text(2, text) catch |e| return map_err(e);
            if (!(stmt.step() catch |e| return map_err(e))) return null;
            return stmt.column_int(0);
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
            const res = handoff_module.run(place, arena, .{ .of = of }) catch |e|
                return Ctx.map_err(e);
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

    var ctx: Ctx = .{
        .scheduler = scheduler,
        .owner = owner,
        .parent = parent,
        .cwd = cwd,
        .policy = policy,
        .skills = skills,
        .model = model,
    };
    const verbs = [_]workflow_runtime.VerbHandler{
        .{
            .verb = .cleanup,
            .name = "cleanup",
            .call = verb_cleanup,
            .ctx = &ctx,
        },
        .{
            .verb = .handoff,
            .name = "handoff",
            .call = verb_handoff,
            .ctx = &ctx,
        },
    };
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
        },
        .verbs = &verbs,
        .exec_mode = runtime_exec_mode(exec_mode),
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
            std.log.warn("workers: workflow fail notice for {s} failed: {t}", .{ owner, send_err });
        };
        return;
    };
    defer outcome.deinit(gpa);

    switch (outcome) {
        .stage => |st| {
            const wf = scheduler.actor.get(index);
            wf.inline_stage_seq = st.step_seq;
            wf.inline_stage_verb = st.kind;
            wf.set(gpa, "inline_stage_key", st.step_key) catch |err| {
                scheduler.fail_inline_stage(index, owner, "inline_stage_key set failed", err);
                return;
            };
            scheduler.set_inline_stage(owner, st) catch |err| {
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
                std.log.warn("workers: inline stage persist for {s} failed: {t}", .{ owner, err });
            };
            if (exec_mode == .inline_background) {
                scheduler.dispatch_inline_background_stage(index, owner, st) catch |err| {
                    std.log.warn(
                        "workers: inline_background dispatch for {s} failed: {t}",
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
                    "workers: clear inline_stage_key for {s} failed: {t}",
                    .{ owner, err },
                );
            };
            scheduler.clear_inline_stage(owner);
            if (outcome != .wait) scheduler.clear_inline_solo_actor(owner);
        },
    }

    const end: actor_module.TurnEnd = switch (outcome) {
        .done => |text| .{ .done = text },
        .failed => |err_text| .{ .failed = .{ .cause = .other, .@"error" = err_text } },
        .wait => |w| .{ .wait = .{ .kind = w.kind, .arg = w.arg, .until_ms = w.until_ms } },
        .stage => unreachable,
    };
    scheduler.send(.{ .turn_ended = .{ .run = index, .end = end } }) catch |err| {
        std.log.warn("workers: workflow turn_ended for {s} failed: {t}", .{ owner, err });
    };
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
        std.log.warn("workers: workflow fail notice for {s} failed: {t}", .{ owner, send_err });
    };
}

/// Wakes any recovered/adopted sleeping workflow whose waited condition already happened.
fn wake_ready_workflows(scheduler: *Scheduler, effects: *Effects) Error!void {
    for (scheduler.actor.entries.items, 0..) |entry, i| {
        const run = &entry.run;
        if (run.role != .workflow or run.state != .sleeping) continue;
        const idx: u32 = @intCast(i);
        switch (run.wait_kind) {
            .worker => {
                const live = if (scheduler.actor.find(run.wait_arg)) |other|
                    scheduler.actor.get(other).state.live()
                else
                    false;
                if (!live) {
                    const arg_copy = try scheduler.gpa.dupe(u8, run.wait_arg);
                    defer scheduler.gpa.free(arg_copy);
                    try scheduler.actor.wake(idx, .{ .worker_ended = arg_copy }, effects);
                }
            },
            .children => {
                if (scheduler.actor.live_children(idx) == 0) {
                    try scheduler.actor.wake(idx, .children_ended, effects);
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

/// Validates `new_code` against the workflow's journal via a side-effect-free dry replay.
/// On match, replaces `workflow_code`, persists it, and resumes the workflow; returns `null`.
/// On mismatch or error, leaves the workflow unchanged and returns the refusal text.
pub fn patch_workflow(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    index: u32,
    new_code: []const u8,
) Error!?[]const u8 {
    const gpa = scheduler.gpa;
    const run = scheduler.actor.get(index);
    const owner = try gpa.dupe(u8, run.id);
    defer gpa.free(owner);
    const args_json = try gpa.dupe(u8, run.workflow_args);
    defer gpa.free(args_json);

    if (try scheduler.dry_run_workflow(
        arena,
        owner,
        new_code,
        args_json,
        run.exec_mode,
    )) |why| return why;

    const old_code = try gpa.dupe(u8, scheduler.actor.get(index).workflow_code);
    defer gpa.free(old_code);

    try scheduler.actor.get(index).set(gpa, "workflow_code", new_code);
    scheduler.send(.{ .@"resume" = .{ .run = index, .text = "patch" } }) catch |err| {
        scheduler.actor.get(index).set(gpa, "workflow_code", old_code) catch |restore_err| {
            std.log.warn("workers: restore workflow_code failed: {t}", .{restore_err});
        };
        scheduler.persist(index) catch |persist_err| {
            std.log.warn("workers: restore workflow_code persist failed: {t}", .{persist_err});
        };
        return err;
    };
    try scheduler.persist(index);
    return null;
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
        if (!live or scheduler.actor.find(row.id) != null) {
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
                "workers: the adopted event of run {s} was not written: {t}",
                .{ run.id, err },
            );
        };
        if (run.state == .running) scheduler.send_end(.{
            .exited = .{ .run = index, .why = LOST },
        });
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

/// Loads the live runs after a restart. A run that was running lost its process with
/// the old host: it is queued again with the cause `host_restart`. Sleeping runs keep
/// sleeping (they have no process); queued runs take slots again. A done run whose end
/// notice a risk review held is held again: the review's step goes on and releases it.
pub fn recover(scheduler: *Scheduler) Error!u32 {
    const gpa = scheduler.gpa;
    const live = try db_module.run_load(scheduler.db, gpa, true);
    defer gpa.free(live);
    var live_taken: usize = 0;
    errdefer for (live[live_taken..]) |*run| run.deinit(gpa);
    const held = try db_module.run_load_held(scheduler.db, gpa);
    defer gpa.free(held);
    var held_taken: usize = 0;
    errdefer for (held[held_taken..]) |*run| run.deinit(gpa);
    const first = scheduler.actor.entries.items.len;
    for (live) |run| {
        if (scheduler.actor.entries.items.len >= actor_module.RUNS_MAX) return error.RunsFull;
        try scheduler.actor.entries.append(gpa, .{ .run = run, .saved = run.state });
        live_taken += 1;
    }
    for (held) |*run| {
        // A run whose cleanup waits is live too: it is loaded once.
        if (scheduler.actor.find(run.id)) |index| {
            run.deinit(gpa);
            held_taken += 1;
            try scheduler.held.append(gpa, index);
            continue;
        }
        if (scheduler.actor.entries.items.len >= actor_module.RUNS_MAX) return error.RunsFull;
        try scheduler.actor.entries.append(gpa, .{ .run = run.*, .saved = run.state });
        held_taken += 1;
        try scheduler.held.append(gpa, @intCast(scheduler.actor.entries.items.len - 1));
    }
    for (first..first + live.len) |index| {
        const run = scheduler.actor.get(@intCast(index));
        if (run.state != .running) continue;
        scheduler.send_end(.{ .exited = .{
            .run = @intCast(index),
            .why = run_module.HOST_GONE,
            .held_review = try scheduler.recovers_review(run),
        } });
    }
    var effects: Effects = .{};
    try scheduler.wake_ready_workflows(&effects);
    try scheduler.actor.receive(.tick, scheduler.clock.wall_ms(), &effects);
    try scheduler.run_effects(&effects, null);
    assert(live_taken == live.len);
    assert(held_taken == held.len);
    return @intCast(live.len + held.len);
}

/// A held review resumes after host loss, but its temporary reviewer still never retries
/// a failed turn or a runner crash.
fn recovers_review(scheduler: *Scheduler, run: *const Run) Error!bool {
    if (!risk_review.is_reviewer(run)) return false;
    const parent = scheduler.actor.find(run.parent) orelse return false;
    const target = scheduler.actor.get(parent);
    if (target.state != .done or target.told or target.risk_review_state != .running) return false;
    var scratch: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer scratch.deinit();
    const review = risk_review.Review.decode(
        scratch.allocator(),
        target.risk_review,
    ) catch |err| switch (err) {
        error.BadReview => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return std.mem.eql(u8, review.run, run.id);
}

const testing = std.testing;

const FakeRunners = struct {
    spawned: std.ArrayList([]const u8) = .empty,
    killed: std.ArrayList([]const u8) = .empty,

    fn runners(fake: *FakeRunners) Runners {
        return .{ .context = fake, .vtable = &.{ .spawn = spawn, .kill = kill } };
    }

    fn spawn(context: *anyopaque, run: *const Run) void {
        const fake: *FakeRunners = @ptrCast(@alignCast(context));
        fake.spawned.append(
            testing.allocator,
            testing.allocator.dupe(u8, run.id) catch unreachable,
        ) catch unreachable;
    }

    fn kill(context: *anyopaque, run: *const Run) void {
        const fake: *FakeRunners = @ptrCast(@alignCast(context));
        fake.killed.append(
            testing.allocator,
            testing.allocator.dupe(u8, run.id) catch unreachable,
        ) catch unreachable;
    }

    fn deinit(fake: *FakeRunners) void {
        for (fake.spawned.items) |id| testing.allocator.free(id);
        for (fake.killed.items) |id| testing.allocator.free(id);
        fake.spawned.deinit(testing.allocator);
        fake.killed.deinit(testing.allocator);
    }
};

const FakePreparer = struct {
    begun: std.ArrayList(u32) = .empty,

    fn preparer(fake: *FakePreparer) Preparer {
        return .{ .context = fake, .begin_fn = begin };
    }

    fn begin(context: *anyopaque, index: u32, _: *const Run) void {
        const fake: *FakePreparer = @ptrCast(@alignCast(context));
        fake.begun.append(testing.allocator, index) catch unreachable;
    }
};

const HoldAll = struct {
    fn decide(_: *anyopaque, _: *const Run) NoticeHook.Decision {
        return .hold;
    }
};

const Rig = struct {
    t: db_module.TestDb,
    fake_clock: clock_module.FakeClock = .{ .wall = 1_000 },
    runners: FakeRunners = .{},
    preparer: FakePreparer = .{},

    fn init() !Rig {
        return .{ .t = try db_module.TestDb.init() };
    }

    fn deinit(rig: *Rig) void {
        rig.runners.deinit();
        rig.preparer.begun.deinit(testing.allocator);
        rig.t.deinit();
    }

    fn scheduler(rig: *Rig, notice: ?NoticeHook) Scheduler {
        return .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
            .notice = notice,
        });
    }
};

fn new_run(id: []const u8, parent: []const u8, worktree: bool) !Run {
    var run: Run = .{ .worktree = worktree, .report = .pass };
    errdefer run.deinit(testing.allocator);
    try run.set(testing.allocator, "id", id);
    try run.set(testing.allocator, "parent", parent);
    try run.set(testing.allocator, "task", "work");
    return run;
}

fn expect_idle_mail(db: Db, expected: ?[]const u8) !void {
    const mails = try db_module.mail_take(db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    if (expected) |text| {
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqual(.notice, mails[0].kind());
        try testing.expectEqual(.first, mails[0].priority);
        try testing.expect(!mails[0].urgent);
        try testing.expectEqualStrings(text, mails[0].text);
    } else {
        try testing.expectEqual(@as(usize, 0), mails.len);
    }
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "workers scheduler idle alarm: waits for the threshold and no running children" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    // It waits in a tool: a long silence is no stall.
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const twenty_minutes = 20 * 60 * 1000;
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // No child yet.

    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .activity = .{ .run = child, .tool = true } });
    try testing.expectEqual(.running, s.actor.get(child).state);
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // The child is still running.
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "worker (yw_p): idle 40 min, 0 running children");

    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // The same idle period.
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "workers scheduler idle alarm: fires at 20 minutes" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    rig.fake_clock.wall += 20 * 60 * 1000 - 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null);
    rig.fake_clock.wall += 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "worker (yw_p): idle 20 min, 0 running children");
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "workers scheduler idle alarm: activity starts a new period" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    const twenty_minutes = 20 * 60 * 1000;
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "worker (yw_p): idle 20 min, 0 running children");

    rig.fake_clock.wall += twenty_minutes;
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // The old timer must not fire.
    rig.fake_clock.wall += twenty_minutes - 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // Almost, but not yet.
    rig.fake_clock.wall += 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "worker (yw_p): idle 20 min, 0 running children");
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "workers scheduler idle alarm: a timer wake starts a new period" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    const twenty_minutes = 20 * 60 * 1000;
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    try s.send(.{ .turn_ended = .{
        .run = parent,
        .end = .{ .wait = .{ .kind = .timer, .until_ms = rig.fake_clock.wall + twenty_minutes } },
    } });
    try testing.expectEqual(.sleeping, s.actor.get(parent).state);
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try testing.expectEqual(.running, s.actor.get(parent).state);
    try testing.expectEqual(3, rig.runners.spawned.items.len);
    try testing.expectEqualStrings("yw_p", rig.runners.spawned.items[2]);
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    try expect_idle_mail(rig.t.db, null);

    rig.fake_clock.wall += twenty_minutes - 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null);
    rig.fake_clock.wall += 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "worker (yw_p): idle 20 min, 0 running children");
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "workers scheduler idle alarm: zero disables it" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    s.actor.config.idle_alarm_min = 0;
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    rig.fake_clock.wall += 20 * 60 * 1000;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null);

    s.actor.config.idle_alarm_min = 20;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "worker (yw_p): idle 20 min, 0 running children");
}

// reference: src/worker_host/actor.odin:362 (the text), src/worker_host/scheduler.odin:1039
// (urgent mail from ymir to the parent); src/worker_host/actor_test.odin:288 checks "said nothing".
test "workers scheduler: a stalled run's parent gets one urgent mail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const run = try s.start(try new_run("yw_q", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = run, .tool = false } });
    rig.fake_clock.wall += Actor.STALL_MS + 1;
    try s.send(.tick);
    try s.send(.tick);
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(mails[0].urgent);
    try testing.expectEqualStrings("[ymir] worker yw_q has said nothing for 10 min while no " ++
        "tool runs (stalled): check on it (worker status), steer or cancel it.", mails[0].text);
}

// reference: src/agent_core/workers_test.odin:782
// reference: src/worker_host/limits_test.odin:40 (test_limits_global)
test "workers scheduler limits: the global limit counts every tree; a change holds at once" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    try limits_module.write(rig.t.db, .{ .global = 2, .session = 4 });
    const a1 = try s.start(try new_run("yw_a1", "sup:a", false));
    const a2 = try s.start(try new_run("yw_a2", "sup:a", false));
    const b1 = try s.start(try new_run("yw_b1", "sup:b", false));
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(a1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(a2).state);
    try testing.expectEqual(run_module.State.queued, s.actor.get(b1).state);
    try testing.expectEqual(run_module.Held.global, s.actor.get(b1).held);
    try testing.expectEqual(@as(u32, 2), s.actor.get(b1).held_max);
    // A change holds without a restart.
    try limits_module.write(rig.t.db, .{ .global = 3, .session = 4 });
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(b1).state);
    try testing.expectEqual(@as(u32, 0), s.actor.get(b1).held_max);
}

test "workers scheduler limits: supervisors use own budget and never wait on worker slots" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    try limits_module.write(rig.t.db, .{ .global = 2, .session = 2 });
    const w1 = try s.start(try new_run("yw_w1", "sup:a", false));
    const w2 = try s.start(try new_run("yw_w2", "sup:a", false));
    var sup1_run = try new_run("yw_s1", "sup:a", false);
    sup1_run.role = .orchestrator;
    const s1 = try s.start(sup1_run);
    const w3 = try s.start(try new_run("yw_w3", "sup:a", false));
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(w1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(w2).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(s1).state);
    try testing.expectEqual(run_module.State.queued, s.actor.get(w3).state);
    try testing.expectEqual(run_module.Held.global, s.actor.get(w3).held);

    // Supervisors have their own cap separate from worker slots.
    s.actor.config.supervisor_slots_max = 1;
    var sup2_run = try new_run("yw_s2", "sup:b", false);
    sup2_run.role = .orchestrator;
    const s2 = try s.start(sup2_run);
    try s.send(.tick);
    try testing.expectEqual(run_module.State.queued, s.actor.get(s2).state);
    try testing.expectEqual(run_module.Held.supervisor, s.actor.get(s2).held);
    try testing.expectEqual(@as(u32, 1), s.actor.get(s2).held_max);
}

// reference: src/worker_host/limits_test.odin:62 (test_limits_session)
test "workers scheduler limits: the session limit counts one tree; another session still starts" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    try limits_module.write(rig.t.db, .{ .global = 4, .session = 2 });
    const a1 = try s.start(try new_run("yw_a1", "sup:a", false));
    try s.send(.tick);
    // a1's child: the same tree.
    const a2 = try s.start(try new_run("yw_a2", "yw_a1", false));
    const a3 = try s.start(try new_run("yw_a3", "sup:a", false));
    const b1 = try s.start(try new_run("yw_b1", "sup:b", false));
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(a1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(a2).state);
    try testing.expectEqual(run_module.State.queued, s.actor.get(a3).state);
    try testing.expectEqual(run_module.Held.session, s.actor.get(a3).held);
    try testing.expectEqual(@as(u32, 2), s.actor.get(a3).held_max);
    try testing.expectEqual(run_module.State.running, s.actor.get(b1).state);
}

test "workers scheduler: runs a request; the end notice is mail to the parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    try s.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .worker, .arg = "yw_c" } },
    } });
    // Two model calls in the turn: a tool call, then the answer.
    try s.send(.{ .turn_ended = .{
        .run = c,
        .end = .{ .done = "child result" },
        .usage = .{ .calls = 2 },
    } });
    // The parent heard the end: its wait ended and a new runner started from its session.
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqualStrings("yw_p", rig.runners.spawned.items[2]);
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings("ymir", mails[0].sender);
    try testing.expectEqual(db_module.MailKind.child_end, mails[0].kind());
    try testing.expectEqualStrings("[ymir_worker completed] **worker** (runId `yw_c`, exit 0)\n" ++
        "Usage: 2 turns, 0 tokens, 0 s active; answer cost own: cost unknown; subtree: cost " ++
        "unknown (excludes summaries and keepwarm)\n\nchild result", mails[0].text);
}

/// The child end notices in `recipient`'s mail that name run `id`.
fn child_ends_of(db: Db, recipient: []const u8, id: []const u8) !usize {
    const mails = try db_module.mail_take(db, testing.allocator, recipient, 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    var buffer: [64]u8 = undefined;
    const needle = try std.mem.print(&buffer, "(runId `{s}`", .{id});
    var count: usize = 0;
    for (mails) |mail| {
        if (mail.kind() != .child_end) continue;
        if (std.mem.find(u8, mail.text, needle) != null) count += 1;
    }
    return count;
}

// no reference test: the reference cancels the children of a failed parent
// (src/worker_host/scheduler.odin:844 at a0301b53d), so no child end outlives it. User
// decision 2026-12-03: the end goes to the nearest live ancestor, else the session.
test "workers scheduler: a child of a failed parent reports to the nearest live ancestor" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    const g1 = try s.start(try new_run("yw_g1", "yw_c", false));
    const g2 = try s.start(try new_run("yw_g2", "yw_c", false));
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (56) Recv failure",
    } } } });
    try testing.expectEqual(run_module.State.running, s.actor.get(g1).state);
    try s.send(.{ .turn_ended = .{ .run = g1, .end = .{ .done = "first result" } } });
    try testing.expectEqual(@as(usize, 0), try child_ends_of(rig.t.db, "yw_c", "yw_g1"));
    try testing.expectEqual(@as(usize, 1), try child_ends_of(rig.t.db, "yw_p", "yw_g1"));
    // With every ancestor ended, the session hears it.
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (52) Empty reply from server",
    } } } });
    try testing.expectEqual(run_module.State.running, s.actor.get(g2).state);
    try s.send(.{ .turn_ended = .{ .run = g2, .end = .{ .done = "second result" } } });
    try testing.expectEqual(@as(usize, 0), try child_ends_of(rig.t.db, "yw_p", "yw_g2"));
    try testing.expectEqual(@as(usize, 1), try child_ends_of(rig.t.db, "sup:s1", "yw_g2"));
}

// no reference test: git grep -n 'MailKind\|child_end' a0301b53d -- src/worker_host
test "supervisor stall A1: scheduler stores child end with its notice" {
    var rig = try Rig.init();
    defer rig.deinit();
    var scheduler = rig.scheduler(NoticeHook.none);
    defer scheduler.deinit();
    const child = try scheduler.start(try new_run("yw_c", "sup:s1", false));
    try scheduler.send(.{ .report = .{
        .run = child,
        .status = .issues,
        .git = "{\"head\":\"0123456789012345678901234567890123456789\"}",
    } });
    try scheduler.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "child result" } } });
    const mail = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 2);
    defer db_module.Mail.free_all(testing.allocator, mail);
    try testing.expectEqual(1, mail.len);
    try testing.expectEqual(db_module.MailKind.child_end, mail[0].kind());
    try testing.expectEqual(.first, mail[0].priority);
    const event = mail[0].child_end orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("yw_c", event.run);
    try testing.expectEqual(.issues, event.status);
    try testing.expectEqual(0, event.exit);
    const tip = event.tip orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("0123456789012345678901234567890123456789", tip);
}

// no reference test: git grep -n 'child_end' a0301b53d -- src/worker_host
// The planner stores the verdict independently of the review's prose.
test "supervisor stall A1: reviewer end keeps the verdict from the plan" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [256]u8 = undefined;
    const root = try std.mem.print(&root_buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var path_buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}/planner.db", .{root}, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.planner, path, .read_write, &refusal);
    defer db.close();
    const steps: []const planner.StepIn = &.{.{ .title = "Review the change" }};
    const plan = (try planner.create(db, "/p", "s1", "Parser", "", steps, 10)).ok;
    const entry = try planner.add_entry(db, plan, 1, .review, .changes, "Details", "yw_r", 11);
    try testing.expect(entry == .ok);
    var scheduler = rig.scheduler(NoticeHook.none);
    defer scheduler.deinit();
    scheduler.options.state_root = root;
    var run = try new_run("yw_r", "sup:s1", false);
    run.role = .reviewer;
    const reviewer = try scheduler.start(run);
    try scheduler.send(.{ .turn_ended = .{ .run = reviewer, .end = .{ .done = "Approved" } } });
    const mail = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 2);
    defer db_module.Mail.free_all(testing.allocator, mail);
    try testing.expectEqual(1, mail.len);
    const event = mail[0].child_end orelse return error.TestUnexpectedResult;
    try testing.expectEqual(.changes, event.verdict orelse return error.TestUnexpectedResult);
}

test "workers scheduler: the end notice counts a turn per assistant message, not per turn end" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    // Two model calls in one turn, as a worker that reads its mail mid-turn.
    try s.send(.{ .usage = .{ .run = c, .call = .{ .input = 3, .output = 1, .calls = 1 } } });
    try s.send(.{ .turn_ended = .{
        .run = c,
        .end = .{ .done = "c" },
        .usage = .{ .input = 4, .output = 2, .calls = 1 },
    } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.find(u8, mails[0].text, "Usage: 2 turns, 10 tokens,") != null);
}

test "workers scheduler: each message counts the active time of the running runs" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    // No tick in between: the usage message of a model call counts the time since the start.
    rig.fake_clock.wall += 1_500;
    try s.send(.{ .usage = .{ .run = c, .call = .{ .calls = 1 } } });
    try testing.expectEqual(1_500, s.actor.get(c).active_ms);
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "child result" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings("[ymir_worker completed] **worker** (runId `yw_c`, exit 0)\n" ++
        "Usage: 1 turns, 0 tokens, 1 s active; answer cost own: cost unknown; subtree: cost " ++
        "unknown (excludes summaries and keepwarm)\n\nchild result", mails[0].text);
}

/// The states of the updates that went out, in order.
const UpdateLog = struct {
    states: [16]run_module.State = undefined,
    len: u32 = 0,

    fn sink(log: *UpdateLog) UpdateSink {
        return .{ .context = log, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, run: *const Run, _: []const u8) void {
        const log: *UpdateLog = @ptrCast(@alignCast(context));
        log.states[log.len] = run.state;
        log.len += 1;
    }
};

test "workers scheduler: a failed run's update goes out once; its told write sends none" {
    var rig = try Rig.init();
    defer rig.deinit();
    var log: UpdateLog = .{};
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .updated = log.sink(),
    });
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try s.send(.{ .usage = .{ .run = w, .call = .{ .calls = 5 } } });
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (7) Failed to connect to 127.0.0.1:9 after 0 ms",
    } } } });
    try testing.expect(s.actor.get(w).told);
    try testing.expectEqualSlices(
        run_module.State,
        &.{ .running, .failed },
        log.states[0..log.len],
    );
}

test "workers scheduler: the end notice's subtree cost and tokens add the child runs; own is the run's" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    const g = try s.start(try new_run("yw_g", "yw_c", false));
    const other = try s.start(try new_run("yw_o", "sup:s1", false));
    try s.send(.{ .usage = .{
        .run = p,
        .call = .{ .input = 10, .output = 5, .cost = 0.25, .calls = 1 },
    } });
    try s.send(.{ .usage = .{
        .run = c,
        .call = .{ .input = 100, .output = 20, .cost = 0.5, .calls = 1 },
    } });
    try s.send(.{ .usage = .{
        .run = g,
        .call = .{ .input = 1, .output = 1, .cost = 1.0, .calls = 1 },
    } });
    try s.send(.{ .usage = .{
        .run = other,
        .call = .{ .input = 1000, .output = 1000, .cost = 8.0, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = g, .end = .{ .done = "g" } } });
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "c" } } });
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .done = "p" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    // Own: the run's cost. Subtree: the run and its child and grandchild, not the sibling.
    try testing.expect(std.mem.find(u8, mails[0].text, "answer cost own: reported $0.25;") != null);
    try testing.expect(std.mem.find(
        u8,
        mails[0].text,
        "subtree: reported $1.75 (excludes summaries and keepwarm)",
    ) != null);
    // The token count is the subtree's: 15 + 120 + 2.
    try testing.expect(std.mem.find(u8, mails[0].text, "Usage: 1 turns, 137 tokens,") != null);
}

test "workers scheduler: a run's end lets its claims go; the next in line gets them" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_a",
        "/p/src/",
        0,
        1,
    )).granted);
    try testing.expect(!(try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_b",
        "/p/src/a.zig",
        0,
        2,
    )).granted);
    try s.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    const bus = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus.holds.items.len);
    try testing.expectEqualStrings("yw_b", bus.holds.items[0].who);
    try testing.expectEqualStrings("/p/src/a.zig", bus.holds.items[0].pattern);
    try testing.expectEqual(@as(usize, 0), bus.wants.items.len);
}

test "workers scheduler: the end notice: status, result and review come before the answer" {
    const review = "{\"reasons\":[\"security: src/auth.zig\"],\"model\":\"p/m\"," ++
        "\"head\":\"0123456789abcdef\",\"verdict\":\"no findings\\nVerdict: approve\"}";
    var run: Run = .{
        .id = "yw_t",
        .state = .done,
        .report = .pass,
        .report_red_green = "{\"line\":\"pass · 01234567 · 1 check ok\",\"evidence\":[]}",
        .risk_review = review,
        .risk_review_state = .done,
    };
    const usage_line = "\nUsage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
        "subtree: cost unknown (excludes summaries and keepwarm)";
    const done = try end_text(testing.allocator, &run, .{}, "the answer", false, .{});
    defer testing.allocator.free(done);
    try testing.expectEqualStrings("[ymir_worker completed] **worker** (runId `yw_t`, exit 0)" ++
        usage_line ++ "\n\nResult: pass · 01234567 · 1 check ok\nRisk review (security: " ++
        "src/auth.zig) by p/m:\nno findings\nVerdict: approve\n\nthe answer", done);
    // A review run without its verdict: the line comes under the head line.
    const unjudged = try end_text(testing.allocator, &run, .{}, "the answer", true, .{});
    defer testing.allocator.free(unjudged);
    try testing.expectEqualStrings("[ymir_worker completed] **worker** (runId `yw_t`, exit 0)" ++
        "\nNo verdict recorded: this review run ended without a kind=review entry, so its " ++
        "report is not an approval. Resume the reviewer to record its verdict: tools.worker{" ++
        "action=\"resume\", id=\"yw_t\", text=\"record your verdict\"}. A verdict you record " ++
        "yourself must come from your own review of the diff; it shows as recorded by you." ++
        usage_line, unjudged[0..std.mem.find(u8, unjudged, "\n\nResult").?]);
    // A blocked report: the status and the next step come first.
    run.report = .blocked;
    run.report_red_green = "{\"line\":\"blocked · 01234567 · no key\",\"evidence\":[]}";
    run.risk_review_state = .none;
    const blocked = try end_text(testing.allocator, &run, .{}, "", false, .{});
    defer testing.allocator.free(blocked);
    const blocked_head = "\n\nStatus: blocked: reported_blocked\nNext: read its summary; " ++
        "remove what blocks it and resume it, or reassign the work\n";
    try testing.expectEqualStrings("[ymir_worker completed] **worker** (runId `yw_t`, exit 0)" ++
        usage_line ++ blocked_head ++ "Result: blocked · 01234567 · no key\n\n", blocked);
    // The branch moved after the review: the line says to review again.
    run.report = .pass;
    run.risk_review_state = .done;
    run.risk_review = "{\"reasons\":[\"gate: build.zig\"],\"head\":\"0123456789abcdef\"," ++
        "\"moved\":\"fedcba9876543210\",\"verdict\":\"Verdict: approve\"}";
    const moved = try end_text(testing.allocator, &run, .{}, "ok", false, .{});
    defer testing.allocator.free(moved);
    try testing.expect(std.mem.endsWith(u8, moved, "\nRisk review (gate: build.zig):\n" ++
        "Verdict: approve\nRisk review covers 01234567; the branch moved to fedcba98 after it: " ++
        "review again before merging\n\nok"));
    try testing.expect(try end_urgent(testing.allocator, &run));
    run.risk_review_state = .none;
    try testing.expect(!try end_urgent(testing.allocator, &run));
}

test "workers scheduler: the end notice shows the open steps of the run's plan before the answer" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [256]u8 = undefined;
    const root = try std.mem.print(&root_buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const plan = plan: {
        var path_buffer: [256]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buffer, "{s}/planner.db", .{root}, 0);
        var refusal: store.Refusal = .{};
        var db = try store.open(.planner, path, .read_write, &refusal);
        defer db.close();
        const steps: []const planner.StepIn = &.{.{ .title = "Build", .who = "yw_w" }};
        break :plan (try planner.create(db, "/p", "s1", "Parser", "", steps, 10)).ok;
    };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .state_root = root,
    });
    defer s.deinit();
    var run = try new_run("yw_w", "sup:s1", false);
    run.plan = plan;
    run.step = 1;
    const w = try s.start(run);
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "ok" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    var want_buffer: [512]u8 = undefined;
    const want = try std.mem.print(&want_buffer, "(excludes summaries and keepwarm)\n\n" ++
        "P{d}.1 Build: incomplete\nThis snapshot is status: it authorizes no restart or " ++
        "resend by itself; your task decides whether to resume this worker.\n\nok", .{plan});
    try testing.expect(std.mem.endsWith(u8, mails[0].text, want));
    // A review run that wrote no review entry: its notice says its report is no approval.
    var review = try new_run("yw_r", "sup:s1", false);
    review.of = try testing.allocator.dupe(u8, "yw_w");
    const r = try s.start(review);
    try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "fine" } } });
    const told = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, told);
    try testing.expectEqual(@as(usize, 1), told.len);
    try testing.expect(std.mem.startsWith(u8, told[0].text, "[ymir_worker completed] " ++
        "**worker** (runId `yw_r`, exit 0)\nNo verdict recorded: this review run ended"));
}

test "workers scheduler: a drift sets the status; its second level tells the parent once" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const w = try s.start(try new_run("yw_d", "sup:s1", false));
    try s.send(.{ .drift = .{ .run = w, .signal = .idle, .level = 1, .text = "t1." } });
    try testing.expectEqual(run_module.Drift.idle, s.actor.get(w).drift);
    const first = Status.status_of(s.actor.get(w), .{});
    try testing.expectEqual(Status.Reason.drifting, first.reason);
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 0), mails.len);
    }
    const second: Msg = .{ .drift = .{ .run = w, .signal = .idle, .level = 2, .text = "t2." } };
    try s.send(second);
    // The same signal and level again tells nothing.
    try s.send(second);
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqualStrings("[ymir focus] worker yw_d drifts (idle, past its " ++
            "threshold twice): t2. Read its activity (worker activity id=yw_d), then steer it " ++
            "back to one concrete deliverable and check, or one bounded finding for read-only " ++
            "work. Do not force edits or cancel solely on this heuristic.", mails[0].text);
        try testing.expect(mails[0].urgent);
    }
    // Back on task: the run works again.
    try s.send(.{ .drift = .{ .run = w, .signal = .none, .level = 0 } });
    try testing.expectEqual(run_module.Drift.none, s.actor.get(w).drift);
    try testing.expectEqual(@as(u8, 0), s.actor.get(w).drift_level);
    try testing.expectEqual(Status.Reason.working, Status.status_of(s.actor.get(w), .{}).reason);
}

test "workers scheduler: a turn without report tells the parent its last text, then its end" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    var run = try new_run("yw_w", "sup:s1", false);
    run.report = .none;
    try run.set(testing.allocator, "name", "wa");
    try run.set(testing.allocator, "task", "work, then report{}");
    const w = try s.start(run);
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "REPORT ALPHA\n" } } });
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqual(db_module.MailKind.notice, mails[0].kind());
        try testing.expectEqualStrings("[ymir_worker no_report] **worker** (runId `yw_w`) wa\n\n" ++
            "Status: queued: report_nudge\nIts turn ended without report{}; the host asked it " ++
            "once to call report{}. Next: wait for its end (it comes next), or steer or " ++
            "cancel it.\n\nLast text:\nREPORT ALPHA", mails[0].text);
    }
    // The nudged turn ends: the end notice follows; no second nudge.
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "ok" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.startsWith(
        u8,
        mails[0].text,
        "[ymir_worker completed] **worker** (runId `yw_w`, exit 0) wa",
    ));
    // The status leads, then the answers of both turns.
    try testing.expect(std.mem.endsWith(
        u8,
        mails[0].text,
        "(excludes summaries and keepwarm)\n\nStatus: idle: no_report (nudged once)\nNext: " ++
            "read its answer; resume it with text that asks for report{}, or accept the " ++
            "answer\n\nREPORT ALPHA\n\n\nok",
    ));
    // The parent must act on it.
    try testing.expect(mails[0].urgent);
}

test "workers scheduler: a cancelled run's notice names who cancelled it and its status" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    try s.send(.{ .cancel = .{ .run = c, .reason = "cancelled by sup:s1" } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings("[ymir_worker cancelled] **worker** (runId `yw_c`, exit 1) " ++
        "(cancelled: cancelled by sup:s1)\nUsage: 0 turns, 0 tokens, 0 s active; answer cost " ++
        "own: cost unknown; subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
        "Status: failed: cancelled\n\n", mails[0].text);
}

test "workers scheduler: a start whose row is not written ends failed with cause start; nothing leaks" {
    var rig = try Rig.init();
    defer rig.deinit();
    // The warnings of the lost start failure and of the close (the row is still lost) are
    // expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    // The run table is gone: the admission's row write fails after the actor took the run.
    try rig.t.db.exec("DROP TABLE run");
    try testing.expectError(error.Sqlite, s.start(try new_run("yw_w", "sup:s1", false)));
    // One owner: the actor keeps the run (its deinit frees it), and the run ended.
    try testing.expectEqual(@as(usize, 1), s.actor.entries.items.len);
    const run = s.actor.get(0);
    try testing.expectEqual(run_module.State.failed, run.state);
    try testing.expectEqual(run_module.EndCause.start, run.cause);
    try testing.expect(std.mem.startsWith(u8, run.@"error", "the start was not admitted: "));
    // The slot it took was asked for no runner; the end asks to end one, if any.
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    try testing.expectEqual(@as(usize, 1), rig.runners.killed.items.len);
    // A later tick does not start it.
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
}

test "workers scheduler: a provider 429 ends the run with an error the parent sees; no quota gate" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    // A start needs no confirm at any quota percentage: quota is data only.
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
    const failure: @import("../providers/types.zig").Failure = .{
        .class = .quota,
        .message = "HTTP 429: usage limit reached",
    };
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = run_module.cause_of_failure(failure),
        .@"error" = failure.message,
    } } } });
    const run = s.actor.get(w);
    try testing.expectEqual(run_module.State.failed, run.state);
    try testing.expectEqual(run_module.EndCause.quota, run.cause);
    // Not retried by the host: one spawn only.
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    // A session's own worker reports to `sup:<session>`, nobody else.
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "supervisor"));
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.startsWith(u8, mails[0].text, "[ymir_worker FAILED] **worker** " ++
        "(runId `yw_w`, exit 1) (failed: HTTP 429: usage limit reached) · cause quota\n"));
    // The run row keeps the error for every client that reads it.
    const rows = try db_module.run_load(rig.t.db, testing.allocator, false);
    defer {
        for (rows) |*row| row.deinit(testing.allocator);
        testing.allocator.free(rows);
    }
    try testing.expectEqualStrings("HTTP 429: usage limit reached", rows[0].@"error");
}

// reference: src/worker_host/report_nudge_test.odin:94
test "workers scheduler: the row keeps the host's status: a planned retry, a call to the parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .connection,
        .@"error" = "connection reset",
    } } } });
    try testing.expect(s.actor.get(w).retry_at != 0);
    _ = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    const call = try db_module.mail_send(rig.t.db, .{
        .event_kind = .call,
        .priority = .interrupt,
        .sender = "yw_c",
        .recipient = "yw_p",
        .text = "which file?",
        .call = true,
    }, 1_000);
    var buffer: [20]u8 = undefined;
    const arg = try std.mem.print(&buffer, "{d}", .{call});
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .wait = .{ .kind = .reply, .arg = arg } } } });
    const rows = try db_module.run_load(rig.t.db, testing.allocator, false);
    defer {
        for (rows) |*row| row.deinit(testing.allocator);
        testing.allocator.free(rows);
    }
    var seen: u32 = 0;
    for (rows) |row| {
        const read = Status.read(&row, .{}).status;
        if (std.mem.eql(u8, row.id, "yw_w")) {
            try testing.expectEqual(Status.Reason.retry_wait, read.reason);
            try testing.expectEqual(Status.Phase.queued, read.phase);
            seen += 1;
        }
        if (std.mem.eql(u8, row.id, "yw_c")) {
            try testing.expectEqual(Status.Reason.needs_answer, read.reason);
            try testing.expectEqual(Status.Phase.blocked, read.phase);
            seen += 1;
        }
    }
    try testing.expectEqual(@as(u32, 2), seen);
    var events = try rig.t.db.prepare("SELECT text FROM event WHERE run = 'yw_w' AND " ++
        "kind = 'status' ORDER BY seq DESC LIMIT 1");
    defer events.finalize();
    try testing.expect(try events.step());
    try testing.expectEqualStrings("queued: retry_wait (connection)", events.column_text(0));
}

test "workers scheduler: a turn end whose row writes fail still ends the run and tells the parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    // The warnings of the failed writes and of the close (the rows and the answer are still
    // lost) are expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{ .kind = .children } } } });
    // The run table is gone: the answer and every row write of the end fail.
    try rig.t.db.exec("DROP TABLE run");
    s.send_end(.{ .turn_ended = .{ .run = c, .end = .{ .done = "child result" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(c).state);
    try testing.expect(s.actor.get(c).told);
    // The parent heard the end: its notice is mail, and a new runner started from its session.
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "yw_p"));
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqualStrings(
        "yw_p",
        rig.runners.spawned.items[rig.runners.spawned.items.len - 1],
    );
}

/// The state of run `id` in its row.
fn row_state(db: Db, id: []const u8) !run_module.State {
    var statement = try db.prepare("SELECT state FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return error.NoRow;
    return std.meta.stringToEnum(run_module.State, statement.column_text(0)) orelse error.BadRow;
}

test "workers scheduler: a row write that fails keeps the change; a later tick writes it again" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    // The warning of the unsaved run is expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try rig.t.db.exec("CREATE TRIGGER no_end BEFORE UPDATE ON run WHEN NEW.state <> 'running' " ++
        "BEGIN SELECT RAISE(ABORT, 'test'); END");
    // The cancel holds in memory and the parent hears it; the row still says running.
    try s.send(.{ .cancel = .{ .run = w } });
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(w).state);
    try testing.expect(s.actor.entries.items[w].unsaved);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_w"));
    // A tick while the store refuses keeps the mark.
    try s.send(.tick);
    try testing.expect(s.actor.entries.items[w].unsaved);
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_w"));
    // The store takes rows again: the next tick writes the end.
    try rig.t.db.exec("DROP TRIGGER no_end");
    try s.send(.tick);
    try testing.expect(!s.actor.entries.items[w].unsaved);
    try testing.expectEqual(run_module.State.cancelled, try row_state(rig.t.db, "yw_w"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

test "workers scheduler: spawn flushes deferred save and refuses an unpersisted run" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;
    // 1. A crash restart within SAVE_EVERY_MS must write attempts=2 before spawning.
    const w = try s.start(try new_run("yw_fast", "sup:s1", false));
    s.send_end(.{ .exited = .{ .run = w, .code = 9 } });
    try testing.expectEqual(@as(u32, 2), rig.runners.spawned.items.len);
    var saved = (try db_module.run_get(rig.t.db, testing.allocator, "yw_fast")) orelse
        return error.NoRow;
    defer saved.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), saved.attempts);
    // 2. An entry whose row has never reached project.db (saved == null) must not spawn.
    const unsaved: u32 = @intCast(s.actor.entries.items.len);
    try s.actor.entries.append(testing.allocator, .{
        .run = try new_run("yw_unwritten", "sup:s1", false),
    });
    try rig.t.db.exec("CREATE TRIGGER no_new_run BEFORE INSERT ON run " ++
        "WHEN NEW.id = 'yw_unwritten' BEGIN SELECT RAISE(ABORT, 'busy'); END");
    try s.send(.tick);
    try testing.expectEqual(@as(u32, 2), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.queued, s.actor.get(unsaved).state);
    try testing.expectEqual(@as(u32, 0), s.actor.get(unsaved).attempts);
    try rig.t.db.exec("DROP TRIGGER no_new_run");
    try s.send(.tick);
    try testing.expectEqual(@as(u32, 3), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_unwritten"));
}

test "workers scheduler: row is visible in project.db before any consumer sees the run id" {
    var rig = try Rig.init();
    defer rig.deinit();
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&rig.t.tmp.sub_path},
        0,
    );
    const Consumer = struct {
        db_path: [:0]const u8,
        updates: u32 = 0,
        preps: u32 = 0,
        spawns: u32 = 0,
        missing: u32 = 0,
        stale: u32 = 0,

        fn check_visible(self: *@This(), run: *const Run) void {
            var refusal: store.Refusal = .{};
            var ro = store.open(.project, self.db_path, .read_only, &refusal) catch {
                self.missing += 1;
                return;
            };
            defer ro.close();
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const got = db_module.run_get(ro, arena_state.allocator(), run.id) catch {
                self.missing += 1;
                return;
            } orelse {
                self.missing += 1;
                return;
            };
            if (got.state != run.state or !std.mem.eql(u8, got.wt_path, run.wt_path)) {
                self.stale += 1;
            }
        }

        fn publish(ctx: *anyopaque, run: *const Run, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.updates += 1;
            self.check_visible(run);
        }

        fn begin(ctx: *anyopaque, _: u32, run: *const Run) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.preps += 1;
            self.check_visible(run);
        }

        fn spawn(ctx: *anyopaque, run: *const Run) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.spawns += 1;
            self.check_visible(run);
        }

        fn kill(_: *anyopaque, _: *const Run) void {}
    };
    var consumer: Consumer = .{ .db_path = db_path };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = .{
            .context = &consumer,
            .vtable = &.{ .spawn = Consumer.spawn, .kill = Consumer.kill },
        },
        .preparer = .{ .context = &consumer, .begin_fn = Consumer.begin },
        .updated = .{ .context = &consumer, .publish_fn = Consumer.publish },
    });
    defer s.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    // 1. A failed initial persist must never publish, prepare or spawn the run id.
    try rig.t.db.exec("CREATE TRIGGER block_insert BEFORE INSERT ON run " ++
        "WHEN NEW.id = 'yw_uncommitted' BEGIN SELECT RAISE(ABORT, 'busy'); END");
    try testing.expectError(
        error.Constraint,
        s.start(try new_run("yw_uncommitted", "sup:s1", false)),
    );
    try testing.expectEqual(@as(u32, 0), consumer.updates);
    try testing.expectEqual(@as(u32, 0), consumer.preps);
    try testing.expectEqual(@as(u32, 0), consumer.spawns);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try rig.t.db.exec("DROP TRIGGER block_insert");

    // 2. A worktree start commits before update/prepare consumers run.
    const w = try s.start(try new_run("yw_wt_race", "sup:s1", true));
    try testing.expectEqual(@as(u32, 1), consumer.preps);
    try testing.expectEqual(@as(u32, 0), consumer.spawns);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try testing.expectEqual(@as(u32, 0), consumer.stale);

    // 3. A failed persist on prepared must not spawn or publish uncommitted wt_path/running.
    try rig.t.db.exec("CREATE TRIGGER block_update BEFORE UPDATE ON run " ++
        "WHEN NEW.id = 'yw_wt_race' BEGIN SELECT RAISE(ABORT, 'busy'); END");
    const updates_before = consumer.updates;
    try s.send(.{ .prepared = .{
        .run = w,
        .outcome = .{ .ready = .{
            .path = "/wt/a",
            .branch = "ymir/yw_wt_race",
            .base = "main",
            .notice = "",
        } },
    } });
    try testing.expectEqual(@as(u32, 0), consumer.spawns);
    try testing.expectEqual(updates_before, consumer.updates);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try testing.expectEqual(@as(u32, 0), consumer.stale);

    // 4. Once the DB accepts writes again, tick commits and spawns with visible wt_path.
    try rig.t.db.exec("DROP TRIGGER block_update");
    try s.send(.tick);
    try testing.expectEqual(@as(u32, 1), consumer.spawns);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try testing.expectEqual(@as(u32, 0), consumer.stale);
}

/// The input tokens of the usage on the row of run `id`.
fn row_input(db: Db, id: []const u8) !i64 {
    var statement = try db.prepare("SELECT data FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return error.NoRow;
    var run = try Run.decode(testing.allocator, statement.column_text(0));
    defer run.deinit(testing.allocator);
    return run.usage().input;
}

/// Counts the run-row writes from here on; `row_writes` reads the count.
fn count_row_writes(db: Db) !void {
    try db.exec("CREATE TEMP TABLE row_writes (n INTEGER NOT NULL)");
    try db.exec("INSERT INTO row_writes VALUES (0)");
    try db.exec("CREATE TEMP TRIGGER row_insert AFTER INSERT ON run " ++
        "BEGIN UPDATE row_writes SET n = n + 1; END");
    try db.exec("CREATE TEMP TRIGGER row_update AFTER UPDATE ON run " ++
        "BEGIN UPDATE row_writes SET n = n + 1; END");
}

fn row_writes(db: Db) !i64 {
    var statement = try db.prepare("SELECT n FROM row_writes");
    defer statement.finalize();
    if (!try statement.step()) return error.NoRow;
    return statement.column_int(0);
}

test "workers scheduler: usage inside the save interval writes the run row once, after it" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    try count_row_writes(rig.t.db);
    const calls_count = 10;
    for (0..calls_count) |_| {
        rig.fake_clock.wall += 100;
        try s.send(.{ .usage = .{ .run = c, .call = .{ .input = 3, .output = 1, .calls = 1 } } });
    }
    try testing.expectEqual(@as(i64, 0), try row_writes(rig.t.db));
    // A tick inside the interval writes nothing; the first tick after it writes the row once.
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 0), try row_writes(rig.t.db));
    rig.fake_clock.wall += SAVE_EVERY_MS;
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 1), try row_writes(rig.t.db));
    try testing.expectEqual(@as(i64, 3 * calls_count), try row_input(rig.t.db, "yw_c"));
    // Nothing waits: a later tick writes nothing.
    rig.fake_clock.wall += SAVE_EVERY_MS;
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 1), try row_writes(rig.t.db));
}

/// A notice hook that reads the row of the run whose end notice is about to go.
const RowAtNotice = struct {
    db: Db,
    state: ?run_module.State = null,
    input: i64 = 0,

    fn decide(context: *anyopaque, run: *const Run) NoticeHook.Decision {
        const seen: *RowAtNotice = @ptrCast(@alignCast(context));
        seen.state = row_state(seen.db, run.id) catch null;
        seen.input = row_input(seen.db, run.id) catch -1;
        return .send;
    }
};

test "workers scheduler: a change of state is on the row before its end notice goes" {
    var rig = try Rig.init();
    defer rig.deinit();
    var seen: RowAtNotice = .{ .db = rig.t.db };
    var s = rig.scheduler(.{ .context = &seen, .decide_fn = RowAtNotice.decide });
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    // The usage waits for its interval; the end inside it does not.
    rig.fake_clock.wall += 100;
    try s.send(.{ .usage = .{ .run = c, .call = .{ .input = 3, .output = 1, .calls = 1 } } });
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_c"));
    try testing.expectEqual(@as(i64, 0), try row_input(rig.t.db, "yw_c"));
    rig.fake_clock.wall += 100;
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "c" } } });
    try testing.expectEqual(@as(?run_module.State, .done), seen.state);
    try testing.expectEqual(@as(i64, 3), seen.input);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

/// The answer on the row of run `id`.
fn row_answer(db: Db, id: []const u8) ![]u8 {
    return (try db_module.run_answer(db, testing.allocator, id)) orelse error.NoRow;
}

test "workers scheduler: an answer write that fails keeps the answer; a later tick writes it and search indexes it" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    // The warnings of the unsaved answer and row are expected here: only errors go to the test
    // output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    const search = @import("../search/search.zig");
    const index = try search.prepare(testing.allocator, rig.t.db);
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    const o = try s.start(try new_run("yw_o", "sup:s2", false));
    try rig.t.db.exec("CREATE TRIGGER no_answer BEFORE UPDATE OF answer ON run WHEN NEW.id = " ++
        "'yw_w' AND NEW.answer <> OLD.answer BEGIN SELECT RAISE(ABORT, 'test'); END");
    s.send_end(.{ .turn_ended = .{ .run = w, .end = .{ .done = "The wombat report." } } });
    // The run ended in memory and keeps its answer; the row has none.
    try testing.expectEqual(run_module.State.done, s.actor.get(w).state);
    try testing.expectEqualStrings("The wombat report.", s.actor.entries.items[w].answer_unsaved.?);
    {
        const answer = try row_answer(rig.t.db, "yw_w");
        defer testing.allocator.free(answer);
        try testing.expectEqualStrings("", answer);
    }
    // The parent got its end notice once, with the kept answer.
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.endsWith(u8, mails[0].text, "\n\nThe wombat report."));
    }
    // Another run ends later and the report scan marks its time.
    rig.fake_clock.set_wall_ms(2_000);
    try s.send(.{ .turn_ended = .{ .run = o, .end = .{ .done = "The emu report." } } });
    try testing.expectEqual(
        sources.Synced{ .written = 1, .scanned = 1 },
        try sources.sync_reports(testing.allocator, index),
    );
    // A tick while the store refuses keeps the answer.
    try s.send(.tick);
    try testing.expectEqualStrings("The wombat report.", s.actor.entries.items[w].answer_unsaved.?);
    {
        const answer = try row_answer(rig.t.db, "yw_w");
        defer testing.allocator.free(answer);
        try testing.expectEqualStrings("", answer);
    }
    // The store takes the answer again: the next tick writes it with the row and frees it.
    try rig.t.db.exec("DROP TRIGGER no_answer");
    try s.send(.tick);
    try testing.expectEqual(@as(?[]u8, null), s.actor.entries.items[w].answer_unsaved);
    try testing.expect(!s.actor.entries.items[w].unsaved);
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_w"));
    {
        const answer = try row_answer(rig.t.db, "yw_w");
        defer testing.allocator.free(answer);
        try testing.expectEqualStrings("The wombat report.", answer);
    }
    // The row ended before the scan's mark: the scan reads the rows again and indexes it.
    try testing.expectEqual(
        sources.Synced{ .written = 1, .scanned = 2 },
        try sources.sync_reports(testing.allocator, index),
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(
        1,
        (try search.query(arena.allocator(), index, .{ .text = "wombat" })).len,
    );
    // No second end notice.
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

test "workers scheduler: the close writes a waiting answer with its row once more" {
    var rig = try Rig.init();
    defer rig.deinit();
    // The warning of the unsaved answer is expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var s = rig.scheduler(NoticeHook.none);
    var closed = false;
    defer if (!closed) s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try rig.t.db.exec("CREATE TRIGGER no_answer BEFORE UPDATE OF answer ON run WHEN NEW.id = " ++
        "'yw_w' AND NEW.answer <> OLD.answer BEGIN SELECT RAISE(ABORT, 'test'); END");
    s.send_end(.{ .turn_ended = .{ .run = w, .end = .{ .done = "The wombat report." } } });
    try testing.expect(s.actor.entries.items[w].answer_unsaved != null);
    try rig.t.db.exec("DROP TRIGGER no_answer");
    s.deinit();
    closed = true;
    const answer = try row_answer(rig.t.db, "yw_w");
    defer testing.allocator.free(answer);
    try testing.expectEqualStrings("The wombat report.", answer);
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_w"));
}

test "workers scheduler: a kept answer is cut at the limit, at the start of a UTF-8 character" {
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

/// Writes a live row that no entry holds, as a lost run table leaves it.
fn lost_row(db: Db, id: []const u8, state: run_module.State) !void {
    var run = try new_run(id, "sup:s1", false);
    defer run.deinit(testing.allocator);
    run.state = state;
    run.restart = .temporary;
    run.created_ms = 1;
    if (state == .sleeping) run.wait_kind = .message;
    try db_module.run_put(db, testing.allocator, &run, "s1", null);
}

test "workers scheduler: resume a failed worker from its row after restart" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const source: Run = .{
        .id = "yw_failed",
        .parent = "sup:s1",
        .state = .failed,
        .cause = .provider,
        .@"error" = "network error",
        .ended_ms = 42,
        .turns = 118,
        .attempts = 1,
        .plan = 23,
        .step = 2,
        .cwd = "/shared/checkout",
        .told = true,
    };
    try db_module.run_put(s.db, testing.allocator, &source, "s1", "last turn");
    try testing.expectEqual(0, try s.recover());
    const index = try s.find_for_resume(source.id) orelse return error.MissingFailedRun;
    try s.send(.{ .@"resume" = .{ .run = index, .text = "" } });
    const run = s.actor.get(index);
    try testing.expectEqual(run_module.State.running, run.state);
    try testing.expectEqualStrings(source.cwd, run.cwd);
    try testing.expect(!run.worktree);
    try testing.expectEqual(source.plan, run.plan);
    try testing.expectEqual(source.step, run.step);
    try testing.expectEqual(source.turns, run.turns);
    try testing.expectEqual(source.attempts + 1, run.attempts);
    try testing.expectEqual(source.ended_ms, run.previous_ended_ms);
    try testing.expectEqual(0, run.ended_ms);
    try testing.expectEqualStrings("", run.@"error");
    const answer = try row_answer(s.db, source.id);
    defer testing.allocator.free(answer);
    try testing.expectEqualStrings("last turn", answer);
}

fn adopted_events(db: Db) !i64 {
    var statement = try db.prepare("SELECT count(*) FROM event WHERE kind = 'adopted'");
    defer statement.finalize();
    _ = try statement.step();
    return statement.column_int(0);
}

test "workers scheduler: a tick adopts the live rows that no entry holds; a running one dies with cause crash" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    try lost_row(rig.t.db, "yw_r", .running);
    try lost_row(rig.t.db, "yw_q", .queued);
    try lost_row(rig.t.db, "yw_s", .sleeping);
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 3), s.actor.entries.items.len);
    try testing.expectEqual(@as(i64, 3), try adopted_events(rig.t.db));
    // The running one lost its agent: it died, its row says so, and its parent heard it.
    const r = s.actor.get(s.actor.find("yw_r").?);
    try testing.expectEqual(run_module.State.died, r.state);
    try testing.expectEqual(run_module.EndCause.crash, r.cause);
    try testing.expectEqualStrings(
        "the agent exited (code -1) before finishing: no scheduler held it " ++
            "(its record was lost); its agent is gone",
        r.@"error",
    );
    try testing.expectEqual(run_module.State.died, try row_state(rig.t.db, "yw_r"));
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqualStrings(
            "[ymir_worker FAILED] **worker** (runId `yw_r`, exit 1) (died: the agent exited " ++
                "(code -1) before finishing: no scheduler held it (its record was lost); " ++
                "its agent is gone) · cause crash\n\nIt was temporary: not restarted.\n" ++
                "Usage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
                "subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
                "Status: failed: crash\nNext: read its error; resume it once the cause is fixed, " ++
                "or do the task another way\n\n",
            mails[0].text,
        );
    }
    // The queued one runs; the sleeping one sleeps on.
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_q").?).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    try testing.expectEqualStrings("yw_q", rig.runners.spawned.items[0]);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(s.actor.find("yw_s").?).state);
    // The next check comes `ADOPT_CHECK_MS` later.
    try lost_row(rig.t.db, "yw_l", .queued);
    try s.send(.tick);
    try testing.expectEqual(@as(?u32, null), s.actor.find("yw_l"));
    rig.fake_clock.wall += ADOPT_CHECK_MS;
    try s.send(.tick);
    try testing.expect(s.actor.find("yw_l") != null);
    try testing.expectEqual(@as(i64, 4), try adopted_events(rig.t.db));
}

test "workers scheduler: recover live rows with blank defaults" {
    var rig = try Rig.init();
    defer rig.deinit();
    var scheduler = rig.scheduler(NoticeHook.none);
    defer scheduler.deinit();
    // Insert the stored JSON directly. The current writer uses names for these defaults.
    try rig.t.db.exec(
        \\INSERT INTO run (id, parent, state, created, data) VALUES
        \\('yw_r', 'sup:s1', 'running', 1, '{"id":"yw_r","parent":"sup:s1","cwd":".",
        \\ "agent":"worker","thinking":"high","thinking_from":"worker_start",
        \\ "state":"running","created_ms":1,"security":"full","restart":"","wait_kind":"",
        \\ "strategy":"","cleanup":"","held":"","cause":"none","retries":{"none":0,
        \\ "done":0,"login":0,"connection":0,"overload":0,"context_limit":0,"start":0,
        \\ "tool":0,"crash":0,"cancelled":0,"host_restart":0,"provider":0,"limit":0,
        \\ "quota":0,"other":0},"activity":"thinking"}'),
        \\('yw_d', 'sup:s1', 'done', 2, '{"id":"yw_d","parent":"sup:s1",
        \\ "state":"done","created_ms":2,"cleanup":"waiting","activity":""}');
    );
    const rows = try db_module.run_load(rig.t.db, testing.allocator, true);
    defer {
        for (rows) |*row| row.deinit(testing.allocator);
        testing.allocator.free(rows);
    }
    try testing.expectEqual(2, rows.len);
    try testing.expectEqual(run_module.Activity.thinking, rows[0].activity);
    try testing.expectEqual(run_module.Restart.transient, rows[0].restart);
    try testing.expectEqual(run_module.WaitKind.none, rows[0].wait_kind);
    try testing.expectEqual(run_module.Strategy.one_for_all, rows[0].strategy);
    try testing.expectEqual(run_module.Cleanup.none, rows[0].cleanup);
    try testing.expectEqual(run_module.Held.none, rows[0].held);
    try testing.expectEqual(run_module.Cleanup.waiting, rows[1].cleanup);
    try testing.expectEqual(run_module.Activity.unknown, rows[1].activity);

    try testing.expectEqual(2, try scheduler.recover());
    const recovered = scheduler.actor.get(scheduler.actor.find("yw_r").?);
    try testing.expectEqual(run_module.Activity.requesting, recovered.activity);
    const host_restart = @backingInt(run_module.EndCause.host_restart);
    try testing.expectEqual(1, recovered.retries.counts[host_restart]);
    try testing.expectEqual(1, rig.runners.spawned.items.len);
    try testing.expectEqualStrings("yw_r", rig.runners.spawned.items[0]);
}

test "workers scheduler: recovered host loss tells the parent why the process is gone" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    try lost_row(rig.t.db, "yw_r", .running);
    try testing.expectEqual(@as(u32, 1), try s.recover());
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir_worker FAILED] **worker** (runId `yw_r`, exit 1) (died: the agent exited " ++
            "(code -1) before finishing: the host that ran it stopped) · cause host_restart" ++
            "\n\nIt was temporary: not restarted.\n" ++
            "Usage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
            "subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
            "Status: failed: host_restart\n" ++
            "Next: resume it: worker{action=\"resume\", id=\"yw_r\"}\n\n",
        mails[0].text,
    );
}

test "workers scheduler: the parent and monitor hear only the crash that stays down" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const index = try s.start(try new_run("yw_crash", "sup:s1", false));
    try db_module.link_add(rig.t.db, "yw_monitor", "yw_crash", .monitor);
    const exited: Msg = .{ .exited = .{ .run = index, .code = 9 } };
    for (0..2) |_| {
        s.send_end(exited);
        try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));
        try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "yw_monitor"));
    }
    s.send_end(exited);
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir_worker FAILED] **worker** (runId `yw_crash`, exit 1) (died: the agent exited " ++
            "(code 9) before finishing) · attempt 3 · cause crash\n\nIt crashed again after 2 " ++
            "automatic restart(s) (at most 2 in 10 min): it stays down. Resume it (worker resume) " ++
            "once what kills it is fixed, or do its task another way.\n" ++
            "Usage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
            "subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
            "Status: failed: crash\nNext: read its error; resume it once the cause is fixed, " ++
            "or do the task another way\n\n",
        mails[0].text,
    );
    const down = try db_module.mail_take(rig.t.db, testing.allocator, "yw_monitor", 10);
    defer db_module.Mail.free_all(testing.allocator, down);
    try testing.expectEqual(@as(usize, 1), down.len);
    try testing.expectEqualStrings(
        "[ymir down] yw_crash (worker) ended: died — the agent exited (code 9) before finishing",
        down[0].text,
    );
}

test "workers scheduler: a monitor gets the down notice; there is no other end text" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try db_module.link_add(rig.t.db, "yw_m", "yw_w", .monitor);
    try db_module.link_add(rig.t.db, "yw_x", "yw_w", .link);
    try s.send(.{ .turn_ended = .{
        .run = w,
        .end = .{ .failed = .{ .cause = .tool, .@"error" = "bad tool" } },
    } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "yw_m", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir down] yw_w (worker) ended: failed — bad tool",
        mails[0].text,
    );
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "yw_x"));
    var old = try rig.t.db.prepare("SELECT count(*) FROM mail WHERE text LIKE '%[ymir end]%'");
    defer old.finalize();
    _ = try old.step();
    try testing.expectEqual(@as(i64, 0), old.column_int(0));
}

test "workers scheduler: the hook holds an end notice until release" {
    var rig = try Rig.init();
    defer rig.deinit();
    var hold_context: u8 = 0;
    var s = rig.scheduler(.{ .context = &hold_context, .decide_fn = HoldAll.decide });
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{ .kind = .children } } } });
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "x" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "yw_p"));
    try testing.expect(try s.release(c));
    try testing.expect(!try s.release(c));
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "yw_p"));
}

// no reference test: git grep -niE 'saved wait|typed.*wait' a0301b53d -- '*_test.odin'
test "typed wait scheduler: a full inbox cannot block a match or the deadline" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const now = s.clock.wall_ms();
    const matched = try s.start(try new_run("yw_match", "sup:s1", false));
    const expired = try s.start(try new_run("yw_expired", "sup:s1", false));
    for ([_]u32{ matched, expired }, [_]i64{ now + 1_000, now }) |run, until| {
        try s.send(.{ .turn_ended = .{ .run = run, .end = .{ .wait = .{
            .kind = .typed,
            .arg = "{\"targets\":[\"yw_child\"]}",
            .until_ms = until,
        } } } });
        const recipient = s.actor.get(run).id;
        for (0..1_025) |_| _ = try db_module.mail_send(rig.t.db, .{
            .event_kind = .message,
            .sender = "yw_other",
            .recipient = recipient,
        }, now);
    }
    _ = try db_module.mail_send(rig.t.db, .{
        .event_kind = .child_end,
        .sender = db_module.SENDER_YMIR,
        .recipient = "yw_match",
        .child_end = .{ .run = "yw_child", .status = .pass, .exit = 0 },
    }, now);
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(expired).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(matched).state);
}

// reference: src/worker_host/mail_state_test.odin:156
test "workers scheduler: a mail row wakes a sleeping run; worktrees are prepared first" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try s.send(.{ .turn_ended = .{ .run = a, .end = .{ .wait = .{ .kind = .message } } } });
    try s.check_mail();
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(a).state);
    _ = try db_module.mail_send(
        rig.t.db,
        .{ .event_kind = .message, .sender = "main", .recipient = "yw_a", .text = "go" },
        5,
    );
    try s.check_mail();
    try testing.expectEqual(run_module.State.running, s.actor.get(a).state);
    const w = try s.start(try new_run("yw_w", "sup:s1", true));
    try testing.expectEqualSlices(u32, &.{w}, rig.preparer.begun.items);
    try testing.expectEqual(run_module.State.queued, s.actor.get(w).state);
    try s.send(.{ .prepared = .{
        .run = w,
        .outcome = .{ .ready = .{ .path = "/wt", .branch = "ymir/yw_w" } },
    } });
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
}

test "workers scheduler: a pause ends the process; the run sleeps through ticks until a resume" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expectEqual(run_module.State.running, s.actor.get(a).state);
    try s.send(.{ .pause = .{ .run = a } });
    try testing.expectEqualStrings("yw_a", rig.runners.killed.items[0]);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(a).state);
    try testing.expectEqual(run_module.WaitKind.paused, s.actor.get(a).wait_kind);
    try testing.expectEqual(run_module.State.sleeping, try row_state(rig.t.db, "yw_a"));
    // A second pause changes nothing; a tick does not wake it.
    try s.send(.{ .pause = .{ .run = a } });
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 1), rig.runners.killed.items.len);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(a).state);
    try s.send(.{ .@"resume" = .{ .run = a, .text = "go on" } });
    try testing.expectEqual(run_module.State.running, s.actor.get(a).state);
}

test "workers scheduler: cancel and reload after a restart" {
    var rig = try Rig.init();
    defer rig.deinit();
    {
        var s = rig.scheduler(NoticeHook.none);
        defer s.deinit();
        const a = try s.start(try new_run("yw_a", "sup:s1", false));
        const b = try s.start(try new_run("yw_b", "sup:s1", false));
        const c = try s.start(try new_run("yw_c", "sup:s1", false));
        try s.send(.{ .cancel = .{ .run = a } });
        try testing.expectEqualStrings("yw_a", rig.runners.killed.items[0]);
        try s.send(.{ .turn_ended = .{
            .run = b,
            .end = .{ .wait = .{ .kind = .timer, .until_ms = 99_999 } },
        } });
        _ = c;
    }
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    try testing.expectEqual(@as(u32, 2), try s.recover());
    const b = s.actor.find("yw_b").?;
    const c = s.actor.find("yw_c").?;
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(b).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(c).state);
    try testing.expectEqual(run_module.EndCause.host_restart, s.actor.get(c).cause);
    try testing.expectEqual(@as(?u32, null), s.actor.find("yw_a"));
}

test {
    // The housekeeping tests: no other test file imports it.
    _ = @import("housekeeping.zig");
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-worker-in-a-long-running-state-that-t.md
test "workers scheduler: a long call with no progress gets one urgent mail with the evidence" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    s.actor.config.idle_alarm_min = 0;
    const FixedCpu = struct {
        cpu: ?u64 = 7,
        fn sample(context: *anyopaque, _: *const Run) ?u64 {
            const probe: *@This() = @ptrCast(@alignCast(context));
            return probe.cpu;
        }
    };
    var fixed: FixedCpu = .{};
    s.options.probe = .{ .context = &fixed, .cpu_fn = FixedCpu.sample };
    const run = try s.start(try new_run("yw_h", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = run, .tool = true, .name = "bash", .call = "make" } });
    // A tick each 30 s for 16 min.
    for (0..32) |_| {
        rig.fake_clock.wall += 30_000;
        try s.send(.tick);
    }
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(mails[0].urgent);
    try testing.expectEqualStrings("[ymir] worker yw_h shows no progress in one long tool call " ++
        "(bash: make, 15 min): CPU 0 for 10 min, no output for 10 min, no wait reason: check on " ++
        "it (worker status), steer or cancel it.", mails[0].text);
}

// no reference test: automatic overnight worker failover via CredentialPool is new in Ymir
test "workers scheduler: failover rotates on login within SafetyCap without escalating" {
    var rig = try Rig.init();
    defer rig.deinit();

    var pool = try credential_pool.CredentialPool.open_memory();
    defer pool.deinit();
    try pool.upsert_slot(.{
        .id = "agy:main",
        .provider = "antigravity",
        .kind = .cli_profile,
        .batch = "impl-med",
        .secret_ref = "profile-1",
    });
    try pool.upsert_slot(.{
        .id = "openai:sub1",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .batch = "impl-med",
        .secret_ref = "tok-1",
    });

    const policy: credential_pool.SettingsRoutingPolicy = .{
        .safety_cap = .{
            .max_effort = .medium,
            .allowed_targets = &.{
                .{ .provider = "antigravity", .max_effort = .medium, .batch = "impl-med" },
                .{ .provider = "openai-chatgpt", .max_effort = .medium, .batch = "impl-med" },
            },
            .require_allowlist = true,
        },
    };

    const IntentCtx = struct {
        fn resolve(
            _: *anyopaque,
            arena: std.mem.Allocator,
            _: *const Run,
        ) error{OutOfMemory}!?credential_pool.RoutingIntent {
            return credential_pool.routing_intent_from_spec(arena, .{
                .batch = "impl-med",
                // Workflow asks for xhigh first (dropped by SafetyCap), then medium.
                .target_specs = &.{
                    "antigravity:claude-sonnet-4-6@medium",
                    "openai-chatgpt:gpt-5.4@xhigh",
                    "openai-chatgpt:gpt-5.4@medium",
                },
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        }
    };
    var dummy_ctx: u8 = 0;

    var s = Scheduler.init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .failover = .{
            .pool = &pool,
            .policy = &policy,
            .routing_intent = .{ .context = &dummy_ctx, .resolve_fn = IntentCtx.resolve },
        },
    });
    defer s.deinit();

    var initial = try new_run("yw_fo1", "sup:s1", false);
    initial.model = try testing.allocator.dupe(u8, "antigravity/claude-sonnet-4-6");
    initial.thinking = .medium;
    const w = try s.start(initial);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // Antigravity fails with Authentication required (.login).
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .login,
        .@"error" = "antigravity: Authentication required",
    } } } });

    // Worker automatically rotated within SafetyCap (never xhigh!) and re-spawned.
    const run = s.actor.get(w);
    try testing.expectEqual(run_module.State.running, run.state);
    try testing.expectEqualStrings("openai-chatgpt/gpt-5.4", run.model);
    try testing.expectEqual(thinking_module.Level.medium, run.thinking.level_of().?);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    try testing.expectEqualStrings(
        "rotated antigravity/claude-sonnet-4-6@medium -> openai-chatgpt/gpt-5.4@medium (login)",
        run.note,
    );

    // Dead Antigravity slot is marked auth_failed in CredentialPool.
    var agy_slot = (try pool.get_slot(testing.allocator, "agy:main")).?;
    defer agy_slot.deinit(testing.allocator);
    try testing.expect(agy_slot.auth_failed);

    // Parent received the concise rotation notice.
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "rotated antigravity/claude-sonnet-4-6@medium -> openai-chatgpt/gpt-5.4@medium (login)",
        mails[0].text,
    );
}

// no reference test: automatic overnight worker failover on 5h quota and all_exhausted is new
test "workers scheduler: failover rotates on 5h quota and fails clearly when all_exhausted" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.fake_clock.wall = 1_700_000_000_000;

    var pool = try credential_pool.CredentialPool.open_memory();
    defer pool.deinit();
    try pool.upsert_slot(.{
        .id = "anth:1",
        .provider = "anthropic",
        .kind = .api_key,
        .secret_ref = "sk-1",
    });
    try pool.upsert_slot(.{
        .id = "oai:1",
        .provider = "openai",
        .kind = .api_key,
        .secret_ref = "sk-2",
    });

    const policy: credential_pool.SettingsRoutingPolicy = .{
        .safety_cap = .{ .max_effort = .medium },
        .default_targets = &.{
            .{ .provider = "anthropic", .model = "claude-sonnet-4-6", .effort = .medium },
            .{ .provider = "openai", .model = "gpt-5.4", .effort = .medium },
        },
    };

    var s = Scheduler.init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .failover = .{
            .pool = &pool,
            .policy = &policy,
        },
    });
    defer s.deinit();

    var initial = try new_run("yw_fo2", "sup:s1", false);
    initial.model = try testing.allocator.dupe(u8, "anthropic/claude-sonnet-4-6");
    initial.thinking = .medium;
    const w = try s.start(initial);

    // First failure: anthropic hits 5h quota -> rotates to openai/gpt-5.4@medium.
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .quota,
        .@"error" = "5h window exhausted",
    } } } });
    const after_first = s.actor.get(w);
    try testing.expectEqual(run_module.State.running, after_first.state);
    try testing.expectEqualStrings("openai/gpt-5.4", after_first.model);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);

    var anth_slot = (try pool.get_slot(testing.allocator, "anth:1")).?;
    defer anth_slot.deinit(testing.allocator);
    try testing.expectEqual(
        rig.fake_clock.wall + credential_pool.WINDOW_5H_MS,
        anth_slot.window_exhausted_until_ms,
    );

    // Second failure: openai ALSO hits 5h quota -> all configured targets exhausted!
    rig.fake_clock.wall += 10_000;
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .quota,
        .@"error" = "5h window exhausted on openai",
    } } } });
    const after_second = s.actor.get(w);
    try testing.expectEqual(run_module.State.failed, after_second.state);
    try testing.expectEqual(run_module.EndCause.quota, after_second.cause);
    try testing.expect(
        std.mem.find(u8, after_second.@"error", "all configured failover targets exhausted") !=
            null,
    );
    try testing.expect(
        std.mem.find(u8, after_second.@"error", "anthropic/claude-sonnet-4-6@medium: window_5h") !=
            null,
    );
    try testing.expect(
        std.mem.find(u8, after_second.@"error", "openai/gpt-5.4@medium: window_5h") != null,
    );
    var expected_next_buf: [64]u8 = undefined;
    const expected_next = try std.fmt.bufPrint(
        &expected_next_buf,
        "earliest next_available_ms={d}",
        .{1_700_000_000_000 + credential_pool.WINDOW_5H_MS},
    );
    try testing.expect(std.mem.find(u8, after_second.@"error", expected_next) != null);
}

test "workers scheduler: subscription cost estimate lands on run row and end notice" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ymir_path_buf: [256]u8 = undefined;
    const ymir_path = std.mem.printSentinel(
        &ymir_path_buf,
        ".zig-cache/tmp/{s}/ymir.db",
        .{&tmp.sub_path},
        0,
    ) catch unreachable;
    var refusal: store.Refusal = .{};
    var ymir_db = try store.open(.ymir, ymir_path, .read_write, &refusal);
    defer ymir_db.close();
    try prices.put_manual(ymir_db, testing.allocator, .{
        .provider = "anthropic",
        .model = "claude-sonnet-4-6",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3.0,\"output\":15.0," ++
            "\"cache_read\":0.3,\"cache_write\":3.75}}",
    });
    var db_pricer: prices.DbPricer = .{ .db = ymir_db, .gpa = testing.allocator };
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    s.options.pricer = db_pricer.pricer();

    // 1. Subscription route (fallback claude-subscription -> anthropic), no reported cost.
    var sub_run = try new_run("yw_sub_cost", "sup:s1", false);
    try sub_run.set(testing.allocator, "model", "claude-subscription/claude-sonnet-4-6");
    const w_sub = try s.start(sub_run);
    try s.send(.{ .usage = .{
        .run = w_sub,
        .call = .{ .input = 100_000, .output = 10_000, .cost = 0, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = w_sub, .end = .{ .done = "sub ok" } } });

    // 2. Provider-reported cost lands in cost_reported alongside cost_estimate.
    var rep_run = try new_run("yw_rep_cost", "sup:s2", false);
    try rep_run.set(testing.allocator, "model", "anthropic/claude-sonnet-4-6");
    const w_rep = try s.start(rep_run);
    try s.send(.{ .usage = .{
        .run = w_rep,
        .call = .{ .input = 100_000, .output = 10_000, .cost = 0.52, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = w_rep, .end = .{ .done = "rep ok" } } });

    // 3. Unpriced model keeps cost_estimate null and notice says cost unknown.
    var unk_run = try new_run("yw_unk_cost", "sup:s3", false);
    try unk_run.set(testing.allocator, "model", "unknown-provider/no-price-model");
    const w_unk = try s.start(unk_run);
    try s.send(.{ .usage = .{
        .run = w_unk,
        .call = .{ .input = 100_000, .output = 10_000, .cost = 0, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = w_unk, .end = .{ .done = "unk ok" } } });

    // Verify SQLite columns directly.
    {
        var stmt = try rig.t.db.prepare(
            "SELECT cost_reported, cost_estimate FROM run WHERE id = 'yw_sub_cost'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqual(@as(f64, 0), stmt.column_float(0));
        try testing.expect(stmt.column_type(1) != .null);
        try testing.expectApproxEqAbs(@as(f64, 0.45), stmt.column_float(1), 1e-9);
    }
    {
        var stmt = try rig.t.db.prepare(
            "SELECT cost_reported, cost_estimate FROM run WHERE id = 'yw_rep_cost'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectApproxEqAbs(@as(f64, 0.52), stmt.column_float(0), 1e-9);
        try testing.expect(stmt.column_type(1) != .null);
        try testing.expectApproxEqAbs(@as(f64, 0.45), stmt.column_float(1), 1e-9);
    }
    {
        var stmt = try rig.t.db.prepare(
            "SELECT cost_reported, cost_estimate FROM run WHERE id = 'yw_unk_cost'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqual(@as(f64, 0), stmt.column_float(0));
        try testing.expect(stmt.column_type(1) == .null);
    }

    // Verify end notices for all three runs.
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.find(
            u8,
            mails[0].text,
            "answer cost own: estimated $0.45; subtree: estimated $0.45",
        ) != null);
    }
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s2", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.find(
            u8,
            mails[0].text,
            "answer cost own: reported $0.52; subtree: reported $0.52",
        ) != null);
    }
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s3", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.find(
            u8,
            mails[0].text,
            "answer cost own: cost unknown; subtree: cost unknown",
        ) != null);
    }
}

test "workers scheduler: cost_text formats small estimates and unknown" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try cost_text(&w, 0, 0.001);
    try testing.expectEqualStrings("estimated <$0.01", w.buffered());
    w = .fixed(&buf);
    try cost_text(&w, 0, null);
    try testing.expectEqualStrings("cost unknown", w.buffered());
    w = .fixed(&buf);
    try cost_text(&w, 0.002, 0.50);
    try testing.expectEqualStrings("reported <$0.01", w.buffered());
}

test "worker model change: known provider id is not refused when a slot shares its label" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [256]u8 = undefined;
    const root = try std.mem.print(&root_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const db_path = try credential_pool.pool_path(testing.allocator, root);
    defer testing.allocator.free(db_path);
    {
        var pool = try credential_pool.CredentialPool.open(db_path);
        defer pool.deinit();
        try pool.upsert_slot(.{
            .id = "openai",
            .provider = "anthropic",
            .kind = .api_key,
            .secret_ref = "sk-fake-1",
        });
        try pool.upsert_slot(.{
            .id = "claude2",
            .provider = "anthropic",
            .kind = .oauth_sub,
            .secret_ref = "sk-fake-2",
        });
    }

    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();
    s.options.state_root = root;
    const w = try s.start(try new_run("yw_m1", "sup:s1", false));
    _ = w;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Known provider id "openai" must not be refused and must not open global.db.
    const ok_why = try s.change_model(arena, "sup:s1", "yw_m1", .{
        .model = "openai/gpt-5",
        .thinking = null,
    });
    try testing.expectEqualStrings("", ok_why);
    try testing.expectEqual(@as(u32, 0), s.slot_lookup_opens);

    // Unknown provider id "claude2" that matches an oauth_sub slot is still refused.
    const bad_why = try s.change_model(arena, "sup:s1", "yw_m1", .{
        .model = "claude2/claude-opus-5-5",
        .thinking = null,
    });
    try testing.expectEqualStrings(
        "\"claude2\" is a credential slot label, not a provider; " ++
            "use claude-subscription/claude-opus-5-5",
        bad_why,
    );
    try testing.expectEqual(@as(u32, 1), s.slot_lookup_opens);

    // A second unknown provider lookup reuses the cached handle instead of reopening global.db.
    const other_why = try s.change_model(arena, "sup:s1", "yw_m1", .{
        .model = "custom-provider/model-x",
        .thinking = null,
    });
    try testing.expectEqualStrings("", other_why);
    try testing.expectEqual(@as(u32, 1), s.slot_lookup_opens);
}

test "workers scheduler: a step limit end notice names step_limit and not provider" {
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
        "",
        false,
        .{},
    );
    defer testing.allocator.free(notice);
    try testing.expect(std.mem.find(u8, notice, "· cause step_limit") != null);
    try testing.expect(std.mem.find(u8, notice, "Status: failed: step_limit") != null);
    try testing.expect(
        std.mem.find(u8, notice, "Next: resume it to continue (worker resume)\n") != null,
    );
    try testing.expect(std.mem.find(u8, notice, "provider") == null);
}

test "workers scheduler: child end mail names cause and deterministic next step" {
    const Case = struct {
        cause: run_module.EndCause,
        state: run_module.State = .failed,
        next: ?[]const u8,
    };
    const read_err =
        "read its error; resume it once the cause is fixed, or do the task another way";
    const resume_c = "resume it: worker{action=\"resume\", id=\"yw_c\"}";
    const cases = [_]Case{
        .{ .cause = .quota, .next = "wait for the quota reset, then worker resume" },
        .{ .cause = .login, .next = "log in to the provider, then worker resume" },
        .{ .cause = .overload, .next = resume_c },
        .{ .cause = .connection, .next = resume_c },
        .{ .cause = .provider, .next = resume_c },
        .{ .cause = .step_limit, .next = "resume it to continue (worker resume)" },
        .{ .cause = .crash, .state = .died, .next = read_err },
        .{ .cause = .host_restart, .state = .died, .next = resume_c },
        .{ .cause = .context_limit, .next = "start a fresh worker from brief_of{id}" },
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

test "workers scheduler: auto-sleeping parent wakes on first child end mail or incoming mail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();

    var p_run = try new_run("yw_p", "sup:s1", false);
    p_run.role = .orchestrator;
    p_run.report = .none;
    const p = try s.start(p_run);
    const c1 = try s.start(try new_run("yw_c1", "yw_p", false));
    const c2 = try s.start(try new_run("yw_c2", "yw_p", false));

    // Parent ends plain-text turn with no report while 2 children are live -> sleeps silently.
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .done = "tracking" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try testing.expectEqual(run_module.State.sleeping, try row_state(rig.t.db, "yw_p"));
    var buf: [256]u8 = undefined;
    try testing.expect((try db_module.mail_pending(rig.t.db, &buf, "sup:s1", "", 0)) == null);

    // First of 2 children finishes -> delivers end mail to parent and wakes parent immediately.
    s.actor.get(c1).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = c1, .end = .{ .done = "c1 ok" } } });
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(c2).state);
    const child_mail = try db_module.mail_pending(rig.t.db, &buf, "yw_p", "", 0);
    try testing.expect(child_mail != null);
    // Mark that mail read before testing incoming mail wake.
    const taken = try db_module.mail_take(rig.t.db, testing.allocator, "yw_p", 10);
    defer {
        for (taken) |*row| row.deinit(testing.allocator);
        testing.allocator.free(taken);
    }

    // Parent ends plain-text turn again while c2 is still live -> sleeps, then wakes on mail.
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .done = "still tracking" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try s.check_mail();
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    _ = try db_module.mail_send(
        rig.t.db,
        .{ .event_kind = .message, .sender = "main", .recipient = "yw_p", .text = "status?" },
        10,
    );
    try s.check_mail();
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
}

test "workers scheduler: patch_workflow accepts matching journaled cleanup step" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();

    const old_code =
        \\local r = cleanup{id = "yw_child"}
        \\sleep{ms = 60000}
        \\return r.ok and "old" or "err"
    ;
    const new_code =
        \\local r = cleanup{id = "yw_child"}
        \\sleep{ms = 60000}
        \\return r.ok and "patched" or "err"
    ;

    const step1 = try workflow_journal.journal_begin(
        rig.t.db,
        "yw_wf",
        .cleanup,
        "{\"id\":\"yw_child\"}",
        1_000,
    );
    try workflow_journal.journal_end(
        rig.t.db,
        step1,
        .{ .done = "{\"ok\":true,\"removed\":true}" },
        1_001,
    );

    var wf_run = try new_run("yw_wf", "sup:s1", false);
    wf_run.role = .workflow;
    try wf_run.set(testing.allocator, "workflow_code", old_code);
    const wf = try s.start(wf_run);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf).state);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const refusal = try s.patch_workflow(arena.allocator(), wf, new_code);
    try testing.expectEqual(@as(?[]const u8, null), refusal);
    try testing.expectEqualStrings(new_code, s.actor.get(wf).workflow_code);

    const steps = try workflow_journal.journal_load(rig.t.db, arena.allocator(), "yw_wf");
    try testing.expectEqual(@as(usize, 2), steps.len);
    try testing.expectEqual(workflow_journal.Verb.cleanup, steps[0].verb);
    try testing.expectEqual(workflow_journal.Verb.sleep, steps[1].verb);
}

test "workers scheduler: patch_workflow refuses diverging journaled cleanup step" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(NoticeHook.none);
    defer s.deinit();

    const old_code =
        \\local r = cleanup{id = "yw_child"}
        \\sleep{ms = 60000}
        \\return r.ok and "old" or "err"
    ;
    const diverging_code =
        \\local r = cleanup{id = "yw_other"}
        \\sleep{ms = 60000}
        \\return r.ok and "bad" or "err"
    ;

    const step1 = try workflow_journal.journal_begin(
        rig.t.db,
        "yw_wf_div",
        .cleanup,
        "{\"id\":\"yw_child\"}",
        1_000,
    );
    try workflow_journal.journal_end(
        rig.t.db,
        step1,
        .{ .done = "{\"ok\":true,\"removed\":true}" },
        1_001,
    );

    var wf_run = try new_run("yw_wf_div", "sup:s1", false);
    wf_run.role = .workflow;
    try wf_run.set(testing.allocator, "workflow_code", old_code);
    const wf = try s.start(wf_run);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf).state);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const refusal = try s.patch_workflow(arena.allocator(), wf, diverging_code);
    try testing.expect(refusal != null);
    try testing.expect(std.mem.find(u8, refusal.?, "diverged at step 1") != null);
    try testing.expectEqualStrings(old_code, s.actor.get(wf).workflow_code);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf).state);

    const steps = try workflow_journal.journal_load(rig.t.db, arena.allocator(), "yw_wf_div");
    try testing.expectEqual(@as(usize, 2), steps.len);
}
