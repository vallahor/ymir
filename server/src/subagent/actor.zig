//! The subagent scheduler as an actor: `receive` takes one `Msg`, changes the run table in
//! memory and lists the `Effect`s that the scheduler must run. It does no I/O, reads no
//! clock and calls nothing outside; the time comes in the message. The scheduler
//! (`scheduler.zig`) runs the effects and feeds their outcomes back as messages.
//!
//! Runs are kept by index in `Actor.entries` and never move while the actor lives, so
//! messages and effects carry an index, not an id or a pointer.

const Actor = @This();

const std = @import("std");
const assert = std.debug.assert;
const run_module = @import("run.zig");
const Run = run_module.Run;
const State = run_module.State;
const EndCause = run_module.EndCause;
const WaitKind = run_module.WaitKind;
const Cleanup = run_module.Cleanup;
const CleanupWhy = run_module.CleanupWhy;
const coord_prompts = @import("../prompts/coordination.zig").scheduler;
const report_expected = @import("status.zig").report_expected;
const result_module = @import("result.zig");
const resume_note = @import("resume_note.zig");
const Tool = @import("wire.zig").Tool;

gpa: std.mem.Allocator,
config: Config,
entries: std.ArrayList(Entry) = .empty,
/// The last change to the login file, if the host can read it.
login_at_ms: i64 = 0,

/// The most runs one actor keeps: every loop over the table stops here.
pub const RUNS_MAX: u32 = 4096;
/// The most effects one message makes.
pub const EFFECTS_MAX: u32 = 512;
/// A running run whose runner says nothing this long is stalled while no tool runs; one that
/// never said a word since its start fails.
pub const STALL_MS: i64 = 10 * 60 * 1000;
const STALL_MIN = @divExact(STALL_MS, std.time.ms_per_min);
const NEVER_ANSWERED = std.fmt.comptimePrint("the agent never answered its prompt in {d} min " ++
    "(hung before its turn: an expired login, a request that never returns?)", .{STALL_MIN});
/// One tool call that runs this long puts the run in the long running state. The same time
/// as `status_push.IDLE_MS`: past it the owner saw the run as idle; now the line says why.
pub const LONG_RUNNING_MS: i64 = 5 * 60 * 1000;
/// A long running call whose checks show no progress this long is told to the parent once:
/// the same patience as `STALL_MS` for a silent run.
pub const LONG_QUIET_MS: i64 = STALL_MS;
/// The first check of a long running call comes this long after the last; each next one
/// comes after half the time, down to `LONG_CHECK_MIN_MS`: the checks get denser with time.
pub const LONG_CHECK_FIRST_MS: i64 = 4 * 60 * 1000;
pub const LONG_CHECK_MIN_MS: i64 = 30 * 1000;
/// The halvings of `LONG_CHECK_FIRST_MS` at most (4 min to 30 s).
const LONG_CHECK_HALVINGS_MAX: u6 = 3;
comptime {
    assert(LONG_CHECK_FIRST_MS >> LONG_CHECK_HALVINGS_MAX == LONG_CHECK_MIN_MS);
}
/// The deepest parent chain walked (session lookup, cancel of a tree).
pub const DEPTH_MAX: u32 = 32;
/// The subagent levels under a session: a run at level `NEST_MAX` starts no subagents. A start
/// that a model repeats in each subagent would else nest past the sidebar width.
pub const NEST_MAX: u32 = 4;
/// The parent prefix of a run that a session started.
pub const SESSION_PREFIX = "sup:";

/// The prompt for a run that goes on from its saved session.
const RETRY_TEXT = "You were interrupted (your process stopped). " ++
    "Go on with the task from where you were; do not redo finished steps.";

/// The prompt for a run that continues automatically after reaching the step limit.
pub const STEP_LIMIT_RESUME_TEXT = "[ymir step limit] Your previous turn reached its step " ++
    "limit. Continue from where you left off; do not redo finished work.";

/// The notice text a run gets when its turn ended without `report{}`.
pub const NUDGE_TEXT = "[ymir report] Your turn ended without report{}. " ++
    "Call report{status, summary, checks} in codemode now (status \"pass\", \"issues\" or " ++
    "\"blocked\"; a pass needs its checks with their exits, unless the run changed no files). " ++
    "Do not redo the work. Then end your turn with a short final answer.";

/// Prefix of the C11 host nudge when a turn ends without `done{}`.
pub const NO_DONE_NUDGE_PREFIX =
    "end with done{} in codemode (flat top-level fields, never result={...}); example: ";
/// Error message when a run ends a second turn without `done{}` after one host nudge.
pub const NO_REPORT_ERROR = "turn ended without done{} after host nudge";

/// The head of a woken run's prompt; the reason follows.
pub const WAKE_PREFIX = "[ymir wake] ";

/// What ended a wait. The woken run's next prompt says it.
pub const Wake = union(enum) {
    message,
    /// The call id whose answer came.
    answer: []const u8,
    time,
    /// The wait's kind and argument; `state`: the state of the run the argument names, when
    /// known (never for a reply wait).
    time_limit: struct { kind: run_module.WaitKind, arg: []const u8, state: ?State },
    /// The run the wait named, as it was given.
    subagent_ended: []const u8,
    children_ended,
    /// A limit plugin answered `continue` on a run it held.
    limit_released,

    fn text(reason: Wake, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return switch (reason) {
            .message => gpa.dupe(u8, WAKE_PREFIX ++ "a message came"),
            .answer => |call| gpa.print(WAKE_PREFIX ++
                "the answer to your call #{s} came", .{call}),
            .time => gpa.dupe(u8, WAKE_PREFIX ++ "the time came"),
            .time_limit => |t| if (t.state) |state|
                gpa.print(
                    WAKE_PREFIX ++ "waited until the time limit ({t} {s}); {s} is {t}",
                    .{ t.kind, t.arg, t.arg, state },
                )
            else
                gpa.print(WAKE_PREFIX ++
                    "waited until the time limit ({t} {s})", .{ t.kind, t.arg }),
            .subagent_ended => |id| gpa.print(WAKE_PREFIX ++ "{s} ended", .{id}),
            .children_ended => gpa.dupe(u8, WAKE_PREFIX ++ "all your subagents ended"),
            .limit_released => gpa.dupe(u8, WAKE_PREFIX ++
                "the limit hold ended; go on with your task"),
        };
    }
};

/// A tree's own limit: runs at once under session `root`, in place of the global and
/// session limits (limits.zig).
pub const TreeSlots = struct { root: []const u8, max: u32 };

pub const Config = struct {
    /// Runs that hold a process at the same time, over all sessions.
    slots_max: u32 = 8,
    /// Runs one session's tree runs at the same time.
    session_slots_max: u32 = 4,
    /// Orchestrators that hold a process at the same time, separate from subagent slots.
    orchestrator_slots_max: u32 = 4,
    /// Automatic restarts of a transient run in `restart_window_ms`.
    restart_max: u32 = 2,
    restart_window_ms: i64 = 10 * 60 * 1000,
    /// A turn that ends without `report{}` is sent back once.
    nudge_report: bool = true,
    /// C11: runs that must end with `done{}` get one host nudge with `deliver_hint`, then fail
    /// with `EndCause.no_report`.
    enforce_done: bool = true,
    idle_alarm_min: u32 = @import("../settings/table.zig").IDLE_ALARM_DEFAULT_MIN,
    /// The tree limits that hold; the slice belongs to the caller and lives until the next
    /// change.
    trees: []const TreeSlots = &.{},
    /// A run that a limit holds has no process and makes no usage: the limit plugins are
    /// asked again after this time, and a `continue` lets it go on.
    limit_recheck_ms: i64 = 60 * 1000,
};

/// How a runner's turn ended.
pub const TurnEnd = union(enum) {
    /// The agent ended its turn; the payload is its last text.
    done: []const u8,
    /// `progress`: a step limit came after commits or file changes in the turn.
    failed: struct { cause: EndCause, @"error": []const u8 = "", progress: bool = false },
    /// The turn ended in a wait: the process ends, the run sleeps.
    wait: struct {
        kind: WaitKind,
        arg: []const u8 = "",
        until_ms: i64 = 0,
        any_child: bool = false,
    },
};

/// The end of a worktree preparation: the tree, or the text of why there is none (it
/// becomes the run's error).
pub const Prepared = union(enum) {
    /// `base`: the branch name of the repository's HEAD (empty: unknown); a run keeps the
    /// first base it gets across its resumes.
    ready: struct {
        path: []const u8,
        branch: []const u8,
        base: []const u8 = "",
        notice: []const u8 = "",
    },
    failed: []const u8,
};

pub const Msg = union(enum) {
    /// A start request. The actor takes the run; its strings must be owned by the actor's
    /// allocator.
    admit: Run,
    /// An effect of the run's admission failed (its row was not written): no reply admits
    /// it, so it ends failed with cause `start`, and a runner asked for it is ended.
    start_failed: struct { run: u32, @"error": []const u8 },
    /// The worktree preparation of a run ended (off the request path).
    prepared: struct { run: u32, outcome: Prepared },
    /// `usage`: the model calls of the turn; they count before the end, so the end's usage
    /// event has them.
    turn_ended: struct { run: u32, end: TurnEnd, usage: run_module.Usage = .{} },
    /// The runner went away before its turn ended. Code -1 means the status is unknown.
    /// The end cause comes from the raw reason, before the exit code goes into the notice.
    exited: Exit,
    /// `reason`: the run's error (who cancelled it); empty: none.
    cancel: struct { run: u32, reason: []const u8 = "" },
    /// A person, owner, or stopping host pauses a live run: its process ends
    /// and it sleeps with its WIP kept until a resume. Its children keep running.
    pause: struct {
        run: u32,
        reason: []const u8 = "",
        cause: run_module.PauseCause = .manual,
    },
    /// The parent (or a person) sends a run text: a done or sleeping run starts again.
    /// `rework`: a workflow sends its work back, so the agent gets the workflow context again.
    @"resume": struct { run: u32, text: []const u8, rework: bool = false },
    /// The run's done{} gave its status.
    /// `git`: the git facts of its checkout as JSON; empty: none.
    report: struct {
        run: u32,
        status: run_module.Report,
        git: []const u8 = "",
        red_green: []const u8 = "",
    },
    /// The bell rang for a new mail row to `run`.
    mail: struct { run: u32, sender: []const u8, reply_to: i64 = 0 },
    /// The scheduler found the interrupt, match, or deadline of a saved inline wait.
    typed_wake: struct { run: u32, text: []const u8, arg: []const u8, keep_wait: bool },
    /// The end notice of `run` reached its parent.
    told: struct { run: u32 },
    /// The time passed: timers and wait timeouts end.
    tick,
    /// A new tool snapshot arrived; `tool`: it names a tool in flight, `name` and `call` (the
    /// short form of the call), its output `bytes` so far and its `wait` (wire.Tool).
    activity: Activity,
    /// The CPU time of the run's tool process tree at a due long running check (`long_due`);
    /// null: not measured. Only a change between two samples means something.
    long_sample: struct { run: u32, cpu: ?u64 },
    /// A check of the run's tree ended (cleanup.zig). `from`: the cleanup state as the
    /// check began; a run that changed since then keeps its new state.
    cleaned: struct { run: u32, from: Cleanup, cleanup: Cleanup, why: []const u8 },
    /// The parent or a person decided a cleanup that waits (checked: cleanup.refusal).
    cleanup_decide: struct { run: u32, how: run_module.CleanupHow },
    /// The runner reported a model call (or the calls since its last report).
    usage: struct { run: u32, call: run_module.Usage },
    /// A limit plugin decided: `stop` ends the run cancelled with cause `limit`; `hold` ends
    /// its process and it sleeps until a resume or a `release`; `release` wakes a held run.
    /// `reason` goes in its `error`.
    limit: struct { run: u32, act: LimitAct, reason: []const u8 },
    /// The runner's agent reported a focus signal at `level`, or none: back on its task.
    /// `text` names the signal and the task.
    drift: struct { run: u32, signal: run_module.Drift, level: u8, text: []const u8 = "" },
};

pub const Activity = struct {
    activity: run_module.Activity = .unknown,
    run: u32,
    tool: bool,
    name: []const u8 = "",
    call: []const u8 = "",
    bytes: u64 = 0,
    wait: run_module.LongWait = .none,
};

pub const Exit = struct {
    run: u32,
    code: i64 = -1,
    why: []const u8 = "",
    tool: ?@import("wire.zig").Tool = null,
};

pub const LimitAct = enum { stop, hold, release };

/// Where a usage event comes from: a model call, the run's end, or the re-check of a run that
/// a limit holds.
pub const UsagePoint = enum { call, end, hold };

pub const Effect = union(enum) {
    /// Write the run row.
    persist: u32,
    /// Prepare the run's worktree on a thread; `prepared` comes back.
    prepare: u32,
    /// Start a runner from the run's session.
    spawn: u32,
    /// End the run's runner process.
    kill: u32,
    /// The run reached an end: the scheduler tells the parent and sends `told` back.
    end_notice: u32,
    /// The run's turn ended without `report{}` and it got the nudge: tell the parent now,
    /// with its last text (its end notice follows after the nudged turn).
    nudge_notice: u32,
    idle_notice: struct { run: u32, minutes: i64 },
    /// The run said nothing for `STALL_MS` while no tool ran: tell its parent once.
    stall_notice: u32,
    /// The checks of the run's long running call showed no progress for `LONG_QUIET_MS`:
    /// tell its parent once, with the evidence (`long_notice_text`).
    long_notice: u32,
    /// Publish a usage event with the run's and its tree's totals (and its last call).
    usage: struct { run: u32, point: UsagePoint },
    /// Tell the parent the run drifts past twice a focus limit; `text` is the message's.
    drift_notice: struct { run: u32, text: []const u8 },
};

/// The active time one tick adds at most (ms): a stalled host loop does not count.
const TICK_ACTIVE_MS_MAX: i64 = 10_000;

pub const Entry = struct {
    run: Run,
    preparing: bool = false,
    wait_mail_fingerprint: ?@import("db.zig").MailFingerprint = null,
    /// The wait kind that woke this run while it is queued for its next runner.
    waking_from_wait: WaitKind = .none,
    waking_any_child: bool = false,
    retained_ready: bool = false,
    /// The wall time its active time was last counted; 0: not since its start.
    tick_ms: i64 = 0,
    activity_ms: ?i64 = null,
    idle_notice_sent: bool = false,
    /// Its runner wrote a line since its start.
    spoke: bool = false,
    /// Its last tool snapshot names a tool: a silence is that tool's work, not a stall.
    tool_running: bool = false,
    /// The output bytes of the tool call in flight, as its last snapshot counts them.
    tool_bytes: u64 = 0,
    /// The checks of a long running call: the output bytes and the CPU sample of the last one
    /// (null: not measured), when each last grew, the checks so far and when the next is due.
    long_bytes: u64 = 0,
    long_cpu: ?u64 = null,
    long_cpu_ms: i64 = 0,
    long_output_ms: i64 = 0,
    long_checks: u32 = 0,
    long_next_ms: i64 = 0,
    long_notice_sent: bool = false,
    /// The run ended and its end notice still waits for `.told` confirmation.
    end_notice_pending: bool = false,
    child_history: enum { unknown, none, some } = .unknown,
    /// The last model call the runner reported.
    last_call: run_module.Usage = .{},
    /// The last row write of the run did not reach project.db: the scheduler writes the row
    /// again on a later tick. Entries never leave the table, so the change waits here.
    unsaved: bool = false,
    /// The run's full last answer whose write did not reach project.db (owned by the actor's
    /// `gpa`): the scheduler writes it with the row on a later tick. Null: nothing waits.
    answer_unsaved: ?[]u8 = null,
    /// What the run's last update to clients showed; null: none went out.
    shown: ?Shown = null,
    /// A change of the running run waits for its row write: the scheduler writes a running
    /// run's row at most every `SAVE_EVERY_MS` while its state stays running.
    dirty: bool = false,
    /// The wall time of the last row write that reached project.db; 0: none yet.
    saved_ms: i64 = 0,
    /// The state that the last row write saved; null: no write yet.
    saved: ?State = null,
    /// Its rows left project.db (lifetime.zig): no lookup finds it, and nothing writes it.
    gone: bool = false,
};

/// The fields of a run that its update to clients (`subagent.updated`) shows.
pub const Shown = struct {
    activity: run_module.Activity,
    state: State,
    plan: @FieldType(Run, "plan"),
    step: @FieldType(Run, "step"),
    usage: run_module.Usage,

    pub fn of(run: *const Run) Shown {
        var usage = run.usage();
        // The update carries the tokens and the cost, not the call count.
        usage.calls = 0;
        return .{
            .activity = run.activity,
            .state = run.state,
            .plan = run.plan,
            .step = run.step,
            .usage = usage,
        };
    }
};

pub const Effects = struct {
    items: [EFFECTS_MAX]Effect = undefined,
    len: u32 = 0,

    pub fn slice(effects: *const Effects) []const Effect {
        return effects.items[0..effects.len];
    }

    fn add(effects: *Effects, effect: Effect) error{EffectsFull}!void {
        // One row write per message is enough: drop a repeated persist.
        if (effect == .persist) {
            for (effects.items[0..effects.len]) |seen| {
                if (seen == .persist and seen.persist == effect.persist) return;
            }
        }
        if (effects.len == EFFECTS_MAX) return error.EffectsFull;
        effects.items[effects.len] = effect;
        effects.len += 1;
    }
};

pub const Error = error{ OutOfMemory, EffectsFull, RunsFull };

pub fn init(gpa: std.mem.Allocator, config: Config) Actor {
    return .{ .gpa = gpa, .config = config };
}

pub fn deinit(actor: *Actor) void {
    for (actor.entries.items) |*entry| {
        entry.run.deinit(actor.gpa);
        if (entry.answer_unsaved) |answer| actor.gpa.free(answer);
    }
    actor.entries.deinit(actor.gpa);
    actor.* = undefined;
}

pub fn find(actor: *const Actor, id: []const u8) ?u32 {
    for (actor.entries.items, 0..) |entry, index| {
        if (entry.gone) continue;
        if (std.mem.eql(u8, entry.run.id, id)) return @intCast(index);
    }
    return null;
}

/// Forgets the entry of run `id`: its rows left project.db (lifetime.zig). The entry keeps its
/// place, so the indices of the other entries stay.
pub fn forget(actor: *Actor, id: []const u8) void {
    const index = actor.find(id) orelse return;
    actor.entries.items[index].gone = true;
}

pub fn get(actor: *Actor, index: u32) *Run {
    return &actor.entries.items[index].run;
}

/// Adds the time since its last count to each running run's active time, at most
/// `TICK_ACTIVE_MS_MAX` per count. The scheduler counts at each tick and after each other
/// message, as often as the reference ticks its running runs.
pub fn count_active(actor: *Actor, now_ms: i64) void {
    for (actor.entries.items) |*entry| {
        const run = &entry.run;
        if (run.state != .running) continue;
        if (entry.tick_ms > 0 and now_ms > entry.tick_ms) {
            run.active_ms += @min(now_ms - entry.tick_ms, TICK_ACTIVE_MS_MAX);
        }
        entry.tick_ms = now_ms;
    }
}

/// Takes one message at wall time `now_ms` and appends its effects to `out`.
pub fn receive(actor: *Actor, msg: Msg, now_ms: i64, out: *Effects) Error!void {
    switch (msg) {
        .admit => |run| {
            if (actor.entries.items.len >= RUNS_MAX) {
                var dropped = run;
                dropped.deinit(actor.gpa);
                return error.RunsFull;
            }
            var owned = run;
            // A start that a limit plugin holds stays queued, with no process, until a
            // re-check answers `continue` or the user resumes it.
            owned.state = .queued;
            if (owned.wait_kind == .limit) {
                owned.wait_until = now_ms + actor.config.limit_recheck_ms;
            }
            if (owned.created_ms == 0) owned.created_ms = now_ms;
            actor.entries.append(actor.gpa, .{ .run = owned }) catch |err| {
                owned.deinit(actor.gpa);
                return err;
            };
            if (actor.find(owned.parent)) |parent| {
                actor.entries.items[parent].child_history = .some;
            }
            try out.add(.{ .persist = @intCast(actor.entries.items.len - 1) });
        },
        .prepared => |p| {
            const entry = &actor.entries.items[p.run];
            entry.preparing = false;
            // A run paused while its tree was made keeps the tree for its resume.
            const paused = entry.run.state == .sleeping and entry.run.wait_kind == .paused;
            if (entry.run.state != .queued and !paused) return;
            switch (p.outcome) {
                .ready => |tree| {
                    try entry.run.set(actor.gpa, "wt_path", tree.path);
                    try entry.run.set(actor.gpa, "wt_branch", tree.branch);
                    if (entry.run.wt_base.len == 0) {
                        try entry.run.set(actor.gpa, "wt_base", tree.base);
                    }
                    try entry.run.set(actor.gpa, "wt_notice", tree.notice);
                    entry.retained_ready = needs_retained_check(&entry.run);
                    if (entry.retained_ready) {
                        entry.run.cleanup = .none;
                        try entry.run.set(actor.gpa, "cleanup_why", "");
                    }
                    try out.add(.{ .persist = p.run });
                },
                .failed => |text| {
                    if (needs_retained_check(&entry.run)) {
                        // A refusal is final for this execution. The caller can resume after
                        // fixing its cause. Do not retry into a checkout whose ownership failed.
                        try actor.end(p.run, .failed, .start, text, now_ms, out);
                    } else {
                        try actor.fail(p.run, .start, text, false, now_ms, out);
                    }
                },
            }
        },
        .start_failed => |f| {
            const run = actor.get(f.run);
            if (run.state.terminal()) return;
            if (run.state == .running) try out.add(.{ .kill = f.run });
            try actor.end(f.run, .failed, .start, f.@"error", now_ms, out);
        },
        .drift => |d| {
            try actor.heard(d.run, now_ms, out);
            const run = actor.get(d.run);
            if (run.drift == d.signal and run.drift_level == d.level) return;
            run.drift = d.signal;
            run.drift_level = if (d.signal == .none) 0 else d.level;
            try out.add(.{ .persist = d.run });
            if (d.signal != .none and d.level >= 2) {
                try out.add(.{ .drift_notice = .{ .run = d.run, .text = d.text } });
            }
        },
        .turn_ended => |t| {
            if (t.usage.calls > 0) try actor.add_call(t.run, t.usage, out);
            try actor.turn_ended(t.run, t.end, now_ms, out);
        },
        .exited => |e| {
            const run = actor.get(e.run);
            if (run.state != .running) return;
            try actor.died(e, now_ms, out);
        },
        .cancel => |c| {
            const run = actor.get(c.run);
            if (run.state.terminal() and run.retry_at == 0) {
                // A cancel of an ended run takes down the children that outlived it.
                try actor.cancel_children(c.run, now_ms, out);
            } else {
                if (run.state == .running) try out.add(.{ .kill = c.run });
                try actor.end(c.run, .cancelled, .cancelled, c.reason, now_ms, out);
            }
        },
        .pause => |p| {
            const entry = &actor.entries.items[p.run];
            const run = &entry.run;
            if (run.state.terminal()) return;
            if (run.state == .sleeping and run.wait_kind == .paused) return;
            if (run.state == .running) try out.add(.{ .kill = p.run });
            park_clear(entry);
            run.state = .sleeping;
            run.held = .none;
            run.held_max = 0;
            run.wait_kind = .paused;
            run.pause_cause = p.cause;
            run.wait_any_child = false;
            run.wait_until = 0;
            try run.set(actor.gpa, "wait_arg", "");
            if (p.reason.len != 0) try run.set(actor.gpa, "error", p.reason);
            try out.add(.{ .persist = p.run });
            // Do not backfill freed slots while the host is stopping.
            if (p.cause == .host_restart) return;
        },
        .report => |r| {
            const run = actor.get(r.run);
            if (run.state.terminal()) return;
            run.report = r.status;
            try run.set(actor.gpa, "report_git", r.git);
            try run.set(actor.gpa, "report_red_green", r.red_green);
            try out.add(.{ .persist = r.run });
        },
        .@"resume" => |r| {
            const run = actor.get(r.run);
            switch (run.state) {
                .done, .sleeping, .failed, .cancelled, .died => {
                    if (run.cleanup == .deleted) return;
                    // A finished run resumes only with something to do (reference:
                    // src/subagent_host/actor.odin:304).
                    if (run.state == .done and r.text.len == 0) return;
                    // The resume starts from what the host knows of the end.
                    if (run.state.terminal()) {
                        const cut: Tool = if (run.state == .died)
                            .{ .name = run.note_tool, .output = run.note_tail }
                        else
                            .{};
                        try actor.note_set(run, run.state, run.cause, run.@"error", cut);
                        run.previous_ended_ms = @max(run.previous_ended_ms, run.ended_ms);
                        run.ended_ms = 0;
                        run.nudged = false;
                        run.no_done_nudged = false;
                        try run.set(actor.gpa, "error", "");
                        switch (run.cleanup) {
                            .waiting, .asked, .approved => {
                                run.cleanup = .none;
                                try run.set(actor.gpa, "cleanup_why", "");
                            },
                            .none, .done, .deleted => {},
                        }
                    } else {
                        try run.set(actor.gpa, "note", "");
                        if (run.wait_kind == .paused or run.wait_kind == .limit) {
                            try run.set(actor.gpa, "error", "");
                        }
                    }
                    // No text: it goes on from where it was (reference:
                    // src/subagent_host/actor.odin:243, :330).
                    const text = if (r.text.len == 0) RETRY_TEXT else r.text;
                    try run.set(actor.gpa, "resume_text", text);
                    try run.set(actor.gpa, "wait_arg", "");
                    run.resume_task = r.text.len != 0;
                    run.held = .none;
                    run.held_max = 0;
                    run.wait_kind = .none;
                    run.pause_cause = .manual;
                    run.wait_any_child = false;
                    if (run.told or run.released) run.retries = .{};
                    run.told = false;
                    run.released = false;
                    run.cleanup_asks = 0;
                    actor.entries.items[r.run].end_notice_pending = false;
                    actor.entries.items[r.run].waking_from_wait = .none;
                    actor.entries.items[r.run].waking_any_child = false;
                    try run.set(actor.gpa, "report_git", "");
                    try run.set(actor.gpa, "report_red_green", "");
                    actor.requeue(r.run);
                    if (r.rework) run.context_due_ms = now_ms;
                    try out.add(.{ .persist = r.run });
                },
                .queued => if (run.wait_kind == .limit) {
                    try actor.limit_clear(r.run);
                    try out.add(.{ .persist = r.run });
                } else if (r.text.len != 0) {
                    if (try actor.append_wake_text(run, r.text)) {
                        run.resume_task = true;
                        try out.add(.{ .persist = r.run });
                    }
                },
                .running => {},
            }
        },
        .mail => |m| {
            const entry = &actor.entries.items[m.run];
            const run = &entry.run;
            const wait_kind, const any_child = switch (run.state) {
                .sleeping => .{ run.wait_kind, run.wait_any_child },
                .queued => .{ entry.waking_from_wait, entry.waking_any_child },
                else => return,
            };
            const wakes = switch (wait_kind) {
                .message => run.state == .sleeping and
                    (run.wait_arg.len == 0 or std.mem.eql(u8, run.wait_arg, m.sender)),
                // A wait argument that is not a call id matches no reply.
                .reply => run.state == .sleeping and m.reply_to != 0 and
                    if (std.fmt.parseInt(i64, run.wait_arg, 10)) |call|
                        m.reply_to == call
                    else |_|
                        false,
                .children => any_child and run.role != .workflow,
                .none, .subagent, .timer, .typed, .paused, .limit => false,
            };
            if (wakes) try actor.wake(
                m.run,
                if (wait_kind == .reply) .{ .answer = run.wait_arg } else .message,
                out,
            );
        },
        .typed_wake => |ready| try actor.wake_typed(ready, out),
        .told => |t| {
            const entry = &actor.entries.items[t.run];
            const run = &entry.run;
            run.told = true;
            run.held = .none;
            run.held_max = 0;
            run.wait_kind = .none;
            run.wait_until = 0;
            entry.end_notice_pending = false;
            try out.add(.{ .persist = t.run });
            try actor.wake_parent(t.run, out);
        },
        .tick => {
            actor.count_active(now_ms);
            for (actor.entries.items, 0..) |*entry, index| {
                const run = &entry.run;
                if (run.retry_at != 0) {
                    const login_changed = run.cause == .login and
                        actor.login_at_ms > run.ended_ms and actor.login_at_ms <= now_ms;
                    if (now_ms >= run.retry_at or login_changed) {
                        try actor.note_set(run, run.state, run.cause, run.@"error", .{});
                        try actor.retry_run(@intCast(index), run.cause, out);
                    }
                    continue;
                }
                if (run.wait_until == 0 or run.wait_until > now_ms) continue;
                const held_start = run.state == .queued and run.wait_kind == .limit;
                if (run.state != .sleeping and !held_start) continue;
                if (run.wait_kind == .paused or run.wait_kind == .typed) continue;
                if (run.wait_kind == .limit) {
                    run.wait_until = now_ms + actor.config.limit_recheck_ms;
                    try out.add(.{ .usage = .{ .run = @intCast(index), .point = .hold } });
                    continue;
                }
                if (run.wait_kind == .timer) {
                    try actor.wake(@intCast(index), .time, out);
                    continue;
                }
                // What it waited on, so a time-limit wake needs no status call.
                const named = if (run.wait_kind == .reply) null else actor.find(run.wait_arg);
                const state: ?State = if (named) |other| actor.get(other).state else null;
                try actor.wake(@intCast(index), .{
                    .time_limit = .{ .kind = run.wait_kind, .arg = run.wait_arg, .state = state },
                }, out);
            }
        },
        .cleaned => |c| {
            const run = actor.get(c.run);
            if (!run.state.terminal() or run.cleanup != c.from) return;
            run.cleanup = c.cleanup;
            try run.set(actor.gpa, "cleanup_why", c.why);
            try out.add(.{ .persist = c.run });
        },
        .cleanup_decide => |d| {
            const run = actor.get(d.run);
            switch (d.how) {
                .approve => run.cleanup = .approved,
                .keep => run.cleanup = .done,
                // The person fixed what blocks: no more asks to the parent.
                .retry, .discard => {
                    run.cleanup = .approved;
                    run.cleanup_asks = @max(run.cleanup_asks, run_module.CLEANUP_ASKS);
                },
            }
            const why = switch (d.how) {
                .keep => CleanupWhy.KEPT ++ ": its worktrees and branches stay",
                .discard => CleanupWhy.DISCARDING,
                .approve, .retry => CleanupWhy.APPROVED,
            };
            try run.set(actor.gpa, "cleanup_why", why);
            try out.add(.{ .persist = d.run });
        },
        .activity => |a| {
            actor.mark_activity(a.run, now_ms);
            const entry = &actor.entries.items[a.run];
            if (entry.run.state == .running) {
                entry.tool_running = a.tool;
                if (entry.run.activity != a.activity) {
                    entry.run.activity = a.activity;
                    try out.add(.{ .persist = a.run });
                }
                try actor.tool_seen(a, now_ms, out);
            }
            try actor.heard(a.run, now_ms, out);
            return;
        },
        .long_sample => |s| return actor.long_check(s.run, s.cpu, now_ms, out),
        .usage => |u| {
            actor.mark_activity(u.run, now_ms);
            try actor.heard(u.run, now_ms, out);
            try actor.add_call(u.run, u.call, out);
        },
        .limit => |l| try actor.limit(l.run, l.act, l.reason, now_ms, out),
    }
    try actor.fill_slots(now_ms, out);
    if (msg == .tick) {
        try actor.stalls(now_ms, out);
        try actor.long_calls(now_ms, out);
        try actor.idle_alarms(now_ms, out);
        try actor.retry_end_notices(out);
    }
}

/// Retries end notices whose earlier delivery or told mark did not complete before `.told`.
fn retry_end_notices(actor: *Actor, out: *Effects) Error!void {
    for (actor.entries.items, 0..) |*entry, i| {
        if (entry.gone or !entry.end_notice_pending) continue;
        const run = &entry.run;
        if (!run.state.terminal() or run.told or run.retry_at != 0) {
            entry.end_notice_pending = false;
            continue;
        }
        const index: u32 = @intCast(i);
        var queued = false;
        for (out.slice()) |effect| {
            if (effect == .end_notice and effect.end_notice == index) {
                queued = true;
                break;
            }
        }
        if (!queued) try out.add(.{ .end_notice = index });
    }
}

/// A line of the run's runner: the run is heard, and its stall ends.
fn heard(actor: *Actor, index: u32, now_ms: i64, out: *Effects) Error!void {
    const entry = &actor.entries.items[index];
    if (entry.run.state != .running) return;
    entry.run.heard_ms = now_ms;
    entry.spoke = true;
    try actor.touch_parent_heard(index, now_ms, out);
    if (!entry.run.stalled) return;
    entry.run.stalled = false;
    try out.add(.{ .persist = index });
}

/// Refreshes a running parent's `heard_ms` when a child shows life or ends, so active child
/// delegation does not trip the parent's stall watchdog right as the last child completes.
fn touch_parent_heard(actor: *Actor, index: u32, now_ms: i64, out: *Effects) Error!void {
    const parent = actor.find(actor.report_to(index)) orelse return;
    const entry = &actor.entries.items[parent];
    if (entry.run.state != .running or !entry.spoke) return;
    if (now_ms > entry.run.heard_ms) entry.run.heard_ms = now_ms;
    if (!entry.run.stalled) return;
    entry.run.stalled = false;
    try out.add(.{ .persist = parent });
}

/// A running run that never said a word for `STALL_MS` since its start hung before its turn:
/// it fails and its runner ends. One that went quiet later, while no tool runs and no child is
/// live, is stalled and its parent is told once.
fn stalls(actor: *Actor, now_ms: i64, out: *Effects) Error!void {
    for (actor.entries.items, 0..) |*entry, i| {
        // A due check can wait for the next tick.
        if (out.len == EFFECTS_MAX) return;
        const index: u32 = @intCast(i);
        const run = &entry.run;
        if (run.state != .running) continue;
        if (!entry.spoke and now_ms - run.started_ms > STALL_MS) {
            try out.add(.{ .kill = index });
            try actor.end(index, .failed, .other, NEVER_ANSWERED, now_ms, out);
        } else if (!run.stalled and !entry.tool_running and
            actor.live_children(index) == 0 and now_ms - run.heard_ms > STALL_MS)
        {
            run.stalled = true;
            try out.add(.{ .persist = index });
            try out.add(.{ .stall_notice = index });
        }
    }
}

/// A tool snapshot of a running run. Another call (another name or call, or none) ends the
/// long running state of the last one.
fn tool_seen(actor: *Actor, a: Activity, now_ms: i64, out: *Effects) Error!void {
    const entry = &actor.entries.items[a.run];
    const run = &entry.run;
    assert(run.state == .running);
    const same = a.tool and run.tool_since_ms > 0 and
        std.mem.eql(u8, run.tool_name, a.name) and std.mem.eql(u8, run.tool_call, a.call);
    if (!same) {
        if (a.tool or run.tool_since_ms > 0) {
            // Publish the new call (or its end), not repeated output of the same call.
            entry.shown = null;
            try out.add(.{ .persist = a.run });
        }
        long_end(run);
        try run.set(actor.gpa, "tool_name", if (a.tool) a.name else "");
        try run.set(actor.gpa, "tool_call", if (a.tool) a.call else "");
        run.tool_since_ms = if (a.tool) now_ms else 0;
    }
    entry.tool_bytes = a.bytes;
    if (run.long_wait != a.wait) {
        run.long_wait = a.wait;
        if (run.long_running) try out.add(.{ .persist = a.run });
    }
}

/// Clears the long running state of `run`'s last call.
fn long_end(run: *Run) void {
    run.long_running = false;
    run.long_check = .none;
    run.long_wait = .none;
    run.long_progress_ms = 0;
}

/// A tool call in flight for `LONG_RUNNING_MS` puts its run in the long running state; its
/// first check is due at once.
fn long_calls(actor: *Actor, now_ms: i64, out: *Effects) Error!void {
    for (actor.entries.items, 0..) |*entry, i| {
        // A due start can wait for the next tick.
        if (out.len == EFFECTS_MAX) return;
        const run = &entry.run;
        if (run.state != .running or !entry.tool_running or run.long_running) continue;
        if (run.tool_since_ms == 0 or now_ms - run.tool_since_ms < LONG_RUNNING_MS) continue;
        run.long_running = true;
        run.long_check = .none;
        run.long_progress_ms = now_ms;
        entry.long_bytes = entry.tool_bytes;
        entry.long_cpu = null;
        entry.long_cpu_ms = now_ms;
        entry.long_output_ms = now_ms;
        entry.long_checks = 0;
        entry.long_next_ms = now_ms;
        entry.long_notice_sent = false;
        try out.add(.{ .persist = @intCast(i) });
    }
}

/// Whether the long running call of run `index` waits for its next check at `now_ms`.
pub fn long_due(actor: *const Actor, index: u32, now_ms: i64) bool {
    const entry = &actor.entries.items[index];
    if (entry.run.state != .running or !entry.run.long_running) return false;
    return now_ms >= entry.long_next_ms;
}

/// The time from check `checks` (from 1) to the next one.
fn long_interval(checks: u32) i64 {
    assert(checks > 0);
    const halvings: u6 = @intCast(@min(checks - 1, LONG_CHECK_HALVINGS_MAX));
    return LONG_CHECK_FIRST_MS >> halvings;
}

/// One check of run `index`'s long running call, with no model: its tool tree's CPU grew,
/// its output grew, or it names a wait (a running child is a subagent wait). The first check
/// is a baseline for the CPU. No progress for `LONG_QUIET_MS` tells the parent once.
fn long_check(actor: *Actor, index: u32, cpu: ?u64, now_ms: i64, out: *Effects) Error!void {
    const entry = &actor.entries.items[index];
    const run = &entry.run;
    if (run.state != .running or !run.long_running) return;
    entry.long_checks += 1;
    entry.long_next_ms = now_ms + long_interval(entry.long_checks);
    const cpu_grew = if (cpu) |sample|
        (if (entry.long_cpu) |last| sample != last else false)
    else
        false;
    entry.long_cpu = cpu;
    if (cpu_grew) entry.long_cpu_ms = now_ms;
    const output_grew = entry.tool_bytes > entry.long_bytes;
    entry.long_bytes = entry.tool_bytes;
    if (output_grew) entry.long_output_ms = now_ms;
    if (run.long_wait == .none and actor.live_children(index) > 0) run.long_wait = .subagent;
    const check: run_module.LongCheck = if (cpu_grew or output_grew)
        .progress
    else if (run.long_wait != .none)
        .waiting
    else if (entry.long_checks == 1)
        .none
    else
        .no_progress;
    run.long_check = check;
    try out.add(.{ .persist = index });
    switch (check) {
        .progress => {
            run.long_progress_ms = now_ms;
            entry.long_notice_sent = false;
            if (now_ms > run.heard_ms) run.heard_ms = now_ms;
            run.stalled = false;
            actor.mark_activity(index, now_ms);
        },
        .waiting => {
            run.long_progress_ms = now_ms;
            entry.long_notice_sent = false;
            if (now_ms > run.heard_ms) run.heard_ms = now_ms;
            run.stalled = false;
        },
        .none => {},
        .no_progress => {
            if (entry.long_notice_sent or now_ms - run.long_progress_ms < LONG_QUIET_MS) return;
            entry.long_notice_sent = true;
            try out.add(.{ .long_notice = index });
        },
    }
}

/// The parent's notice of run `index`'s long running call with no progress, in the words of
/// the stall notice, with the evidence of the checks. Owned by `gpa`.
pub fn long_notice_text(
    actor: *Actor,
    gpa: std.mem.Allocator,
    index: u32,
    now_ms: i64,
) error{OutOfMemory}![]u8 {
    const entry = &actor.entries.items[index];
    assert(entry.run.long_running);
    var text: std.Io.Writer.Allocating = .init(gpa);
    errdefer text.deinit();
    write_long_notice(&text.writer, entry, now_ms) catch return error.OutOfMemory;
    return text.toOwnedSlice();
}

fn write_long_notice(w: *std.Io.Writer, entry: *const Entry, now_ms: i64) std.Io.Writer.Error!void {
    const minute = std.time.ms_per_min;
    const run = &entry.run;
    try w.print("[ymir] subagent {s} shows no progress in one long tool call ({s}", .{
        run.id,
        run.tool_name,
    });
    if (run.tool_call.len > 0) try w.print(": {s}", .{run.tool_call});
    try w.print(", {d} min): ", .{@divFloor(now_ms - run.tool_since_ms, minute)});
    if (entry.long_cpu != null) {
        try w.print("CPU 0 for {d} min", .{@divFloor(now_ms - entry.long_cpu_ms, minute)});
    } else {
        try w.writeAll("CPU not measured");
    }
    try w.print(coord_prompts.LONG_NOTICE_NEXT_FMT, .{
        @divFloor(now_ms - entry.long_output_ms, minute),
        run.id,
    });
}

fn mark_activity(actor: *Actor, index: u32, now_ms: i64) void {
    const entry = &actor.entries.items[index];
    if (entry.run.state == .running) {
        entry.activity_ms = now_ms;
        entry.idle_notice_sent = false;
    }
}

fn idle_alarms(actor: *Actor, now_ms: i64, out: *Effects) Error!void {
    const minute_ms = 60 * std.time.ms_per_s;
    const delay = actor.config.idle_alarm_min;
    if (delay == 0) return;
    for (actor.entries.items, 0..) |entry, index| {
        // Timer and launch effects take precedence. A due alarm can wait for the next tick.
        if (out.len == EFFECTS_MAX) return;
        if (entry.run.state != .running or entry.run.parent.len == 0) continue;
        if (entry.idle_notice_sent or entry.child_history == .none) continue;
        const elapsed = now_ms -| (entry.activity_ms orelse entry.run.started_ms);
        if (elapsed < @as(i64, delay) * minute_ms) continue;
        if (actor.has_running_child(entry.run.id)) continue;
        try out.add(.{ .idle_notice = .{
            .run = @intCast(index),
            .minutes = @divFloor(elapsed, minute_ms),
        } });
    }
}

fn has_running_child(actor: *const Actor, parent: []const u8) bool {
    for (actor.entries.items) |entry| {
        if (entry.run.state != .running) continue;
        if (std.mem.eql(u8, entry.run.parent, parent)) return true;
    }
    return false;
}

/// A call that arrives after the end still counts: spend is never dropped.
fn add_call(actor: *Actor, index: u32, call: run_module.Usage, out: *Effects) Error!void {
    const entry = &actor.entries.items[index];
    entry.run.add_usage(call);
    // A turn is one assistant message: one model call, as the reference's usage_count.
    entry.run.turns += call.calls;
    // A sum of several calls is no context size: the last single call stays.
    if (call.calls == 1) {
        entry.run.context_tokens = call.input + call.cache_read + call.cache_write + call.output;
    }
    entry.last_call = call;
    try out.add(.{ .persist = index });
    try out.add(.{ .usage = .{ .run = index, .point = .call } });
}

fn requires_done(run: *const Run) bool {
    return switch (run.role) {
        .subagent, .reviewer, .specialist, .orchestrator => true,
        .main, .oracle, .consultant, .workflow => false,
    };
}

/// Formats the C11 host nudge prompt with the run's task-kind delivery form.
pub fn format_no_done_nudge(
    gpa: std.mem.Allocator,
    kind: run_module.TaskKind,
) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(
        gpa,
        "{s}{s}.",
        .{ NO_DONE_NUDGE_PREFIX, result_module.done_hint(kind) },
    );
}

fn turn_ended(actor: *Actor, index: u32, turn: TurnEnd, now_ms: i64, out: *Effects) Error!void {
    const run = actor.get(index);
    if (run.state != .running) return;
    switch (turn) {
        .done => |text| {
            run.retries = .{};
            try run.set(actor.gpa, "result", Run.first_line(text));
            // An LLM parent ending a turn without a report while children are still live
            // sleeps until any child finishes or mail arrives, instead of terminating or
            // nudging. A Lua workflow script returns `.done` only when the script finishes
            // (its waits use `.wait` / `.typed`), so it must not be forced back to sleep.
            if (run.role != .workflow and run.report == .none and run.cleanup == .none and
                actor.live_children(index) > 0)
            {
                const entry = &actor.entries.items[index];
                park_clear(entry);
                entry.wait_mail_fingerprint = null;
                run.state = .sleeping;
                run.wait_kind = .children;
                run.wait_any_child = true;
                try run.set(actor.gpa, "wait_arg", "");
                run.wait_until = 0;
                try out.add(.{ .persist = index });
                return;
            }
            // C11: runs that must end with done{} get one host nudge, then fail no_report.
            if (actor.config.enforce_done and run.report == .none and
                run.cleanup == .none and requires_done(run))
            {
                if (!run.no_done_nudged) {
                    run.no_done_nudged = true;
                    run.nudged = true;
                    const nudge = try format_no_done_nudge(actor.gpa, run.kind);
                    defer actor.gpa.free(nudge);
                    try run.set(actor.gpa, "resume_text", nudge);
                    try run.set(actor.gpa, "note", "");
                    run.resume_task = false;
                    actor.requeue(index);
                    try out.add(.{ .persist = index });
                    try out.add(.{ .nudge_notice = index });
                    return;
                }
                try actor.end(index, .failed, .no_report, NO_REPORT_ERROR, now_ms, out);
                return;
            }
            // Only a run that should end with report{} gets the nudge (04 §2.4).
            if (actor.config.nudge_report and run.report == .none and !run.nudged and
                run.cleanup == .none and report_expected(run))
            {
                run.nudged = true;
                try run.set(actor.gpa, "resume_text", NUDGE_TEXT);
                try run.set(actor.gpa, "note", "");
                run.resume_task = false;
                actor.requeue(index);
                try out.add(.{ .persist = index });
                try out.add(.{ .nudge_notice = index });
                return;
            }
            try actor.end(index, .done, .done, "", now_ms, out);
        },
        .failed => |f| try actor.fail(index, f.cause, f.@"error", f.progress, now_ms, out),
        .wait => |w| {
            const entry = &actor.entries.items[index];
            run.retries = .{};
            park_clear(entry);
            entry.wait_mail_fingerprint = null;
            run.state = .sleeping;
            run.wait_kind = w.kind;
            run.wait_any_child = w.any_child;
            try run.set(actor.gpa, "wait_arg", w.arg);
            run.wait_until = w.until_ms;
            try out.add(.{ .persist = index });
            // A wait for something that already happened ends at once.
            if (w.kind != .paused and w.kind != .limit and
                w.until_ms > 0 and w.until_ms <= now_ms)
            {
                try actor.wake(index, .time, out);
            } else if (w.kind == .children and actor.live_children(index) == 0) {
                try actor.wake(index, .children_ended, out);
            } else if (w.kind == .subagent) {
                if (actor.find(w.arg)) |other| {
                    const target = actor.get(other);
                    if (target.state.terminal() and target.told) {
                        try actor.wake(index, .{ .subagent_ended = w.arg }, out);
                    }
                }
            }
        },
    }
}

fn limit(
    actor: *Actor,
    index: u32,
    act: LimitAct,
    reason: []const u8,
    now_ms: i64,
    out: *Effects,
) Error!void {
    const run = actor.get(index);
    if (run.state.terminal()) return;
    switch (act) {
        .stop => {
            if (run.state == .running) try out.add(.{ .kill = index });
            try actor.end(index, .cancelled, .limit, reason, now_ms, out);
        },
        .hold => {
            if (run.wait_kind == .limit and (run.state == .sleeping or run.state == .queued)) {
                return;
            }
            if (run.state == .running) try out.add(.{ .kill = index });
            park_clear(&actor.entries.items[index]);
            run.state = .sleeping;
            run.held = .none;
            run.held_max = 0;
            run.wait_kind = .limit;
            run.wait_any_child = false;
            run.wait_until = now_ms + actor.config.limit_recheck_ms;
            try run.set(actor.gpa, "wait_arg", "");
            try run.set(actor.gpa, "error", reason);
            try out.add(.{ .persist = index });
        },
        .release => {
            if (run.wait_kind != .limit) return;
            switch (run.state) {
                // A held start has not run yet: it takes a slot with its own task.
                .queued => {
                    try actor.limit_clear(index);
                    try out.add(.{ .persist = index });
                },
                .sleeping => {
                    try run.set(actor.gpa, "error", "");
                    try actor.wake(index, .limit_released, out);
                },
                .running, .done, .failed, .cancelled, .died => {},
            }
        },
    }
}

/// Ends the limit hold of a queued start: its reason goes, and it may take a slot.
fn limit_clear(actor: *Actor, index: u32) error{OutOfMemory}!void {
    const run = actor.get(index);
    assert(run.state == .queued);
    assert(run.wait_kind == .limit);
    run.held = .none;
    run.held_max = 0;
    run.wait_kind = .none;
    run.wait_any_child = false;
    run.wait_until = 0;
    try run.set(actor.gpa, "error", "");
}

fn died(
    actor: *Actor,
    exit: Exit,
    now_ms: i64,
    out: *Effects,
) Error!void {
    const index = exit.run;
    const run = actor.get(index);
    const why = exit.why;
    const code = exit.code;
    const cause = run_module.cause_of_death(why);
    const message = if (why.len > 0)
        try actor.gpa.print("the agent exited (code {d}) before finishing: {s}", .{ code, why })
    else
        try actor.gpa.print("the agent exited (code {d}) before finishing", .{code});
    defer actor.gpa.free(message);
    const cut = exit.tool orelse Tool{};
    if (run.resume_text.len == 0) {
        if (exit.tool) |tool| {
            const tail = trim_tool_output(tool.output);
            const text = try actor.gpa.print(
                RETRY_TEXT ++
                    " Your last command ({s}) was interrupted when your process died; " ++
                    "its output so far: {s}. It was not run again.",
                .{ tool.name, if (tail.len > 0) tail else "(none)" },
            );
            actor.gpa.free(run.resume_text);
            run.resume_text = text;
            run.resume_task = false;
        }
    }
    if (!run.released) {
        if (cause == .host_restart and run.restart == .transient) {
            const spent = run.retries.counts[@backingInt(cause)];
            if (run_module.retry_delay_ms(cause, spent) != null) {
                try actor.note_set(run, .died, cause, message, cut);
                try actor.retry_run(index, cause, out);
                return;
            }
        } else if (run.restart == .transient) {
            if (now_ms - run.window_at > actor.config.restart_window_ms) {
                run.window_at = now_ms;
                run.window_n = 0;
            }
            if (run.window_n < actor.config.restart_max) {
                if (run.resume_text.len == 0) try run.set(actor.gpa, "resume_text", RETRY_TEXT);
                try actor.note_set(run, .died, cause, message, cut);
                run.window_n += 1;
                run.restarts += 1;
                run.cause = cause;
                actor.requeue(index);
                try out.add(.{ .persist = index });
                return;
            }
        }
    }
    // A later resume of the dead run tells the cut output too.
    try run.set(actor.gpa, "note_tool", cut.name);
    try run.set(actor.gpa, "note_tail", cut.output);
    run.death_code = code;
    try actor.end(index, .died, cause, message, now_ms, out);
}

/// Sets the head of the resume note for an end in `state`, and the tool call `cut` that a
/// death cut (an empty name: none).
fn note_set(
    actor: *Actor,
    run: *Run,
    state: State,
    cause: EndCause,
    message: []const u8,
    cut: Tool,
) Error!void {
    const note = try resume_note.head(actor.gpa, state, cause, message);
    actor.gpa.free(run.note);
    run.note = note;
    try run.set(actor.gpa, "note_tool", cut.name);
    try run.set(actor.gpa, "note_tail", cut.output);
}

/// Trim the Unicode whitespace around the subagent's output, without changing its contents.
fn trim_tool_output(output: []const u8) []const u8 {
    const view = std.unicode.Utf8View.init(output) catch return output;
    var iterator = view.iterator();
    var start = output.len;
    var end_byte: usize = 0;
    // Each pass consumes a code point in the bounded tool snapshot.
    while (iterator.nextCodepoint()) |point| {
        switch (point) {
            '\t'...'\r',
            ' ',
            0x85,
            0xa0,
            0x1680,
            0x2000...0x200a,
            0x2028,
            0x2029,
            0x202f,
            0x205f,
            0x3000,
            => {},
            else => {
                const width = std.unicode.utf8CodepointSequenceLength(point) catch unreachable;
                start = @min(start, iterator.i - width);
                end_byte = iterator.i;
            },
        }
    }
    return output[@min(start, end_byte)..end_byte];
}

/// A failure that will resume gives up its slot, but does not tell its parent or clean up.
/// A step limit resumes an orchestrator once; it resumes another run once, and only after
/// `progress` (commits or file changes in the turn).
fn fail(
    actor: *Actor,
    index: u32,
    cause: EndCause,
    message: []const u8,
    progress: bool,
    now_ms: i64,
    out: *Effects,
) Error!void {
    const run = actor.get(index);
    if (cause == .step_limit and (run.is_orchestrator() or progress) and !run.released) {
        const count = &run.retries.counts[@backingInt(EndCause.step_limit)];
        if (count.* == 0) {
            try actor.note_set(run, .failed, cause, message, .{});
            try run.set(actor.gpa, "resume_text", STEP_LIMIT_RESUME_TEXT);
            try run.set(actor.gpa, "error", "");
            run.resume_task = false;
            count.* = 1;
            run.restarts += 1;
            run.cause = cause;
            run.previous_ended_ms = @max(run.previous_ended_ms, run.ended_ms);
            run.ended_ms = 0;
            run.nudged = false;
            run.no_done_nudged = false;
            actor.requeue(index);
            try out.add(.{ .persist = index });
            return;
        }
    }
    if (run.restart == .transient and !run.released) {
        const spent = run.retries.counts[@backingInt(cause)];
        if (run_module.retry_delay_ms(cause, spent)) |delay_ms| {
            try run.set(actor.gpa, "error", message);
            run.state = .failed;
            run.cause = cause;
            run.ended_ms = now_ms;
            run.held = .none;
            run.held_max = 0;
            run.wait_kind = .none;
            run.wait_any_child = false;
            run.wait_until = 0;
            run.retry_at = @max(1, now_ms +| delay_ms);
            try out.add(.{ .persist = index });
            return;
        }
    }
    try actor.end(index, .failed, cause, message, now_ms, out);
}

fn retry_run(actor: *Actor, index: u32, cause: EndCause, out: *Effects) Error!void {
    const run = actor.get(index);
    if (run.resume_text.len == 0) try run.set(actor.gpa, "resume_text", RETRY_TEXT);
    try run.set(actor.gpa, "error", "");
    const count = &run.retries.counts[@backingInt(cause)];
    assert(count.* < run_module.RUN_RETRY_MAX);
    count.* += 1;
    run.restarts += 1;
    run.cause = cause;
    run.previous_ended_ms = @max(run.previous_ended_ms, run.ended_ms);
    run.ended_ms = 0;
    run.nudged = false;
    run.no_done_nudged = false;
    actor.requeue(index);
    try out.add(.{ .persist = index });
}

fn park_clear(entry: *Entry) void {
    const run = &entry.run;
    run.stalled = false;
    run.activity = .unknown;
    run.tool_since_ms = 0;
    long_end(run);
    entry.tool_running = false;
    entry.tool_bytes = 0;
    entry.activity_ms = null;
    entry.idle_notice_sent = false;
    entry.tick_ms = 0;
    entry.spoke = false;
    entry.waking_from_wait = .none;
    entry.waking_any_child = false;
}

fn has_wake_segment(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    if (std.mem.eql(u8, haystack, needle)) return true;
    var offset: usize = 0;
    while (std.mem.findPos(u8, haystack, offset, needle)) |pos| {
        const left_ok = pos == 0 or haystack[pos - 1] == '\n';
        const after = pos + needle.len;
        const right_ok = after == haystack.len or haystack[after] == '\n';
        if (left_ok and right_ok) return true;
        offset = pos + 1;
    }
    return false;
}

fn append_wake_text(actor: *Actor, run: *Run, text: []const u8) error{OutOfMemory}!bool {
    if (text.len == 0 or has_wake_segment(run.resume_text, text)) return false;
    if (run.resume_text.len == 0) {
        try run.set(actor.gpa, "resume_text", text);
        return true;
    }
    const combined = try std.fmt.allocPrint(actor.gpa, "{s}\n{s}", .{ run.resume_text, text });
    actor.gpa.free(run.resume_text);
    run.resume_text = combined;
    return true;
}

fn requeue(actor: *Actor, index: u32) void {
    const entry = &actor.entries.items[index];
    const run = &entry.run;
    run.state = .queued;
    run.retry_at = 0;
    run.wait_kind = .none;
    run.pause_cause = .manual;
    run.wait_any_child = false;
    run.wait_until = 0;
    run.stalled = false;
    run.held = .none;
    run.held_max = 0;
    run.lock_wait = false;
    run.tool_since_ms = 0;
    long_end(run);
    entry.wait_mail_fingerprint = null;
    entry.activity_ms = null;
    entry.idle_notice_sent = false;
    entry.tool_running = false;
    entry.tool_bytes = 0;
    entry.tick_ms = 0;
    entry.spoke = false;
}

/// The run goes on in a new runner; its prompt says what woke it.
pub fn wake(actor: *Actor, index: u32, why: Wake, out: *Effects) Error!void {
    const entry = &actor.entries.items[index];
    const run = &entry.run;
    const text = try why.text(actor.gpa);
    defer actor.gpa.free(text);
    switch (run.state) {
        .running => return,
        .queued => {
            if (try actor.append_wake_text(run, text)) {
                try out.add(.{ .persist = index });
            }
            return;
        },
        .sleeping => {},
        .done, .failed, .cancelled, .died => return,
    }
    const prev_wait = run.wait_kind;
    const prev_any_child = run.wait_any_child;
    try run.set(actor.gpa, "resume_text", text);
    try run.set(actor.gpa, "note", "");
    try run.set(actor.gpa, "wait_arg", "");
    run.resume_task = false;
    actor.requeue(index);
    entry.waking_from_wait = prev_wait;
    entry.waking_any_child = prev_any_child;
    try out.add(.{ .persist = index });
}

fn wake_typed(actor: *Actor, ready: @FieldType(Msg, "typed_wake"), out: *Effects) Error!void {
    const entry = &actor.entries.items[ready.run];
    const run = &entry.run;
    switch (run.state) {
        .running => return,
        .queued => {
            const added = try actor.append_wake_text(run, ready.text);
            const arg_changed = !std.mem.eql(u8, run.wait_arg, ready.arg);
            if (arg_changed) try run.set(actor.gpa, "wait_arg", ready.arg);
            run.wait_kind = .typed;
            run.wait_any_child = false;
            if (!ready.keep_wait) run.wait_until = 0;
            if (added or arg_changed) try out.add(.{ .persist = ready.run });
            return;
        },
        .sleeping => assert(run.wait_kind == .typed),
        .done, .failed, .cancelled, .died => return,
    }
    const deadline = run.wait_until;
    try run.set(actor.gpa, "resume_text", ready.text);
    try run.set(actor.gpa, "note", "");
    try run.set(actor.gpa, "wait_arg", ready.arg);
    run.resume_task = false;
    actor.requeue(ready.run);
    entry.waking_from_wait = .none;
    entry.waking_any_child = false;
    // The new process needs the delivery order, even if this wake used up the wait.
    run.wait_kind = .typed;
    run.wait_any_child = false;
    if (ready.keep_wait) run.wait_until = deadline;
    try out.add(.{ .persist = ready.run });
}

/// Ends a run: its state, cause, end time, the end notice, and what the end does to
/// its group and its children.
fn end(
    actor: *Actor,
    index: u32,
    state: State,
    cause: EndCause,
    message: []const u8,
    now_ms: i64,
    out: *Effects,
) Error!void {
    assert(state.terminal());
    const entry = &actor.entries.items[index];
    const run = &entry.run;
    run.previous_ended_ms = @max(run.previous_ended_ms, run.ended_ms);
    run.retry_at = 0;
    run.state = state;
    run.cause = cause;
    run.ended_ms = now_ms;
    run.held = .none;
    run.held_max = 0;
    run.wait_kind = .none;
    run.pause_cause = .manual;
    run.wait_any_child = false;
    run.wait_until = 0;
    try run.set(actor.gpa, "wait_arg", "");
    run.told = false;
    run.stalled = false;
    entry.end_notice_pending = true;
    entry.waking_from_wait = .none;
    entry.waking_any_child = false;
    try actor.touch_parent_heard(index, now_ms, out);
    if (message.len != 0) try run.set(actor.gpa, "error", message);
    // Each end writes its resume note head; a fresh subagent's brief shows it before any resume.
    const note = try resume_note.head(actor.gpa, state, cause, run.@"error");
    actor.gpa.free(run.note);
    run.note = note;
    // What it made waits for its cleanup; the execution state stays terminal apart from it.
    const refused_restore = cause == .start and needs_retained_check(run);
    if (run.wt_path.len != 0 and run.cleanup == .none and !refused_restore) {
        run.cleanup = .waiting;
        try run.set(actor.gpa, "cleanup_why", CleanupWhy.PHYSICAL);
    }
    try out.add(.{ .persist = index });
    try out.add(.{ .end_notice = index });
    try out.add(.{ .usage = .{ .run = index, .point = .end } });
    if (state == .done) return;
    try actor.group_fallout(index, now_ms, out);
    // Explicit cancel takes the subtree down. A terminally failed/died workflow also cancels its
    // live children so no headless workflow children remain orphaned. Other limit stops or
    // resumable failures leave children running; `tell` lists them in the parent's end notice.
    const cancel_subtree = (state == .cancelled and cause == .cancelled) or
        (run.role == .workflow and (state == .failed or state == .died) and run.retry_at == 0);
    if (cancel_subtree) try actor.cancel_children(index, now_ms, out);
}

/// Each live child of run `index` ends cancelled, and its own subtree with it.
fn cancel_children(actor: *Actor, index: u32, now_ms: i64, out: *Effects) Error!void {
    var cancelled: u32 = 0;
    while (cancelled < RUNS_MAX) : (cancelled += 1) {
        const child = actor.first_live_child(index) orelse break;
        if (actor.get(child).state == .running) try out.add(.{ .kill = child });
        try actor.end(child, .cancelled, .cancelled, "parent ended", now_ms, out);
    }
}

/// Who hears the end of run `index`: its parent, or past a parent that failed or died for
/// good, the nearest live ancestor, else the session at the top. A parent that waits for
/// its automatic retry still hears it.
pub fn report_to(actor: *Actor, index: u32) []const u8 {
    var recipient = actor.get(index).parent;
    var depth: u32 = 0;
    while (depth < DEPTH_MAX) : (depth += 1) {
        const parent = actor.find(recipient) orelse return recipient;
        const run = actor.get(parent);
        if (run.retry_at != 0) return recipient;
        switch (run.state) {
            .failed, .died => recipient = run.parent,
            .cancelled => if (run.cause != .cancelled) {
                recipient = run.parent;
            } else return recipient,
            .queued, .running, .sleeping, .done => return recipient,
        }
    }
    return recipient;
}

/// The members of the ended run's group that its strategy cancels: all live ones
/// (one_for_all) or those started after it (rest_for_one, by created_ms, then id).
fn group_fallout(actor: *Actor, index: u32, now_ms: i64, out: *Effects) Error!void {
    const ended = actor.get(index).*;
    if (ended.group.len == 0) return;
    for (0..actor.entries.items.len) |i| {
        if (i == index) continue;
        const member = actor.get(@intCast(i));
        if (!member.state.live() and member.retry_at == 0) continue;
        if (!std.mem.eql(u8, member.group, ended.group) or
            !std.mem.eql(u8, member.parent, ended.parent)) continue;
        const hit = switch (ended.strategy) {
            .one_for_all => true,
            .rest_for_one => member.created_ms > ended.created_ms or
                (member.created_ms == ended.created_ms and
                    std.mem.order(u8, member.id, ended.id) == .gt),
        };
        if (!hit) continue;
        if (member.state == .running) try out.add(.{ .kill = @intCast(i) });
        try actor.end(@intCast(i), .cancelled, .cancelled, "group member ended", now_ms, out);
    }
}

fn first_live_child(actor: *Actor, index: u32) ?u32 {
    const id = actor.get(index).id;
    for (actor.entries.items, 0..) |entry, i| {
        if (entry.run.state.live() or entry.run.retry_at != 0) {
            if (std.mem.eql(u8, entry.run.parent, id)) return @intCast(i);
        }
    }
    return null;
}

pub fn live_children(actor: *Actor, index: u32) u32 {
    const id = actor.get(index).id;
    var count: u32 = 0;
    for (actor.entries.items) |entry| {
        if (entry.run.state.live() or entry.run.retry_at != 0) {
            if (std.mem.eql(u8, entry.run.parent, id)) count += 1;
        }
    }
    return count;
}

/// Matches an `any_child` wait filter: empty `wait_arg` matches every child; a comma-separated
/// list matches only children whose run id is in the list.
pub fn wait_arg_matches(wait_arg: []const u8, id: []const u8) bool {
    if (wait_arg.len == 0) return true;
    var it = std.mem.splitScalar(u8, wait_arg, ',');
    while (it.next()) |token| {
        if (std.mem.eql(u8, token, id)) return true;
    }
    return false;
}

/// The parent hears the end: a parent that waits for this subagent, or for its children
/// when none is live, wakes.
fn wake_parent(actor: *Actor, index: u32, out: *Effects) Error!void {
    const run = actor.get(index);
    const parent = actor.find(actor.report_to(index)) orelse return;
    const entry = &actor.entries.items[parent];
    const waiting = &entry.run;
    const wait_kind, const any_child = switch (waiting.state) {
        .sleeping => .{ waiting.wait_kind, waiting.wait_any_child },
        .queued => .{ entry.waking_from_wait, entry.waking_any_child },
        else => return,
    };
    const any_matches = any_child and
        (waiting.state != .sleeping or wait_arg_matches(waiting.wait_arg, run.id));
    const wakes = switch (wait_kind) {
        .subagent => waiting.state == .sleeping and std.mem.eql(u8, waiting.wait_arg, run.id),
        .children => any_matches or actor.live_children(parent) == 0,
        .none, .message, .reply, .timer, .typed, .paused, .limit => false,
    };
    if (wakes) try actor.wake(
        parent,
        if (wait_kind == .subagent)
            .{ .subagent_ended = waiting.wait_arg }
        else if (any_matches and actor.live_children(parent) > 0)
            .{ .subagent_ended = run.id }
        else
            .children_ended,
        out,
    );
}

/// The session at the root of a run's tree: the text after `sup:`, or "" when unknown.
pub fn session_of(actor: *Actor, index: u32) []const u8 {
    var current = index;
    var depth: u32 = 0;
    while (depth < DEPTH_MAX) : (depth += 1) {
        const parent = actor.get(current).parent;
        if (std.mem.startsWith(u8, parent, SESSION_PREFIX)) return parent[SESSION_PREFIX.len..];
        current = actor.find(parent) orelse return "";
    }
    return "";
}

/// The level of a run that `parent` starts: 1 for a session's own run, 2 under it, ...
/// An unknown subagent parent counts as one level.
pub fn level_under(actor: *Actor, parent: []const u8) u32 {
    var level: u32 = 1;
    var current = parent;
    while (level < DEPTH_MAX) : (level += 1) {
        if (current.len == 0 or std.mem.startsWith(u8, current, SESSION_PREFIX)) return level;
        const index = actor.find(current) orelse return level + 1;
        current = actor.get(index).parent;
    }
    return level;
}

/// The totals of every run in the tree of the session at the root of `index`; a run
/// whose root is unknown is its own tree.
pub fn tree_usage(actor: *Actor, index: u32) run_module.Usage {
    const session = actor.session_of(index);
    var total: run_module.Usage = .{};
    for (0..actor.entries.items.len) |i| {
        const other: u32 = @intCast(i);
        if (other != index) {
            if (session.len == 0 or !std.mem.eql(u8, actor.session_of(other), session)) continue;
        }
        total.add(actor.get(other).usage());
    }
    return total;
}

/// The totals of `index` and of every run under it (its children, their children, ...):
/// the subtree of the end notice.
pub fn subtree_usage(actor: *Actor, index: u32) run_module.Usage {
    const id = actor.get(index).id;
    var total: run_module.Usage = .{};
    for (0..actor.entries.items.len) |i| {
        var current: u32 = @intCast(i);
        var depth: u32 = 0;
        while (depth < DEPTH_MAX) : (depth += 1) {
            if (current == index) {
                total.add(actor.get(@intCast(i)).usage());
                break;
            }
            const parent = actor.get(current).parent;
            if (std.mem.eql(u8, parent, id)) {
                total.add(actor.get(@intCast(i)).usage());
                break;
            }
            current = actor.find(parent) orelse break;
        }
    }
    return total;
}

fn tree_max(actor: *const Actor, session: []const u8) ?u32 {
    for (actor.config.trees) |tree| {
        if (std.mem.eql(u8, tree.root, session)) return tree.max;
    }
    return null;
}

fn running_in(actor: *Actor, session: []const u8) u32 {
    var count: u32 = 0;
    for (0..actor.entries.items.len) |i| {
        const run = actor.get(@intCast(i));
        if (run.state != .running or run.role == .orchestrator) continue;
        if (std.mem.eql(u8, actor.session_of(@intCast(i)), session)) count += 1;
    }
    return count;
}

fn needs_retained_check(run: *const Run) bool {
    return run.wt_ref.len != 0 or run.wt_saved_path.len != 0 or run.wt_restoring;
}

/// Queued runs take free slots in creation order. A run that needs a worktree is
/// prepared first, off the request path; it holds no slot while git works.
fn fill_slots(actor: *Actor, now_ms: i64, out: *Effects) Error!void {
    var running_subagents: u32 = 0;
    var running_orchestrators: u32 = 0;
    for (actor.entries.items) |entry| {
        if (entry.run.state != .running) continue;
        if (entry.run.role == .orchestrator) {
            running_orchestrators += 1;
        } else {
            running_subagents += 1;
        }
    }
    for (actor.entries.items, 0..) |*entry, i| {
        const index: u32 = @intCast(i);
        const run = &entry.run;
        if (run.state != .queued or entry.preparing) continue;
        if (run.wait_kind == .limit) continue;
        const retained = run.worktree and needs_retained_check(run);
        if (run.worktree and !retained and run.wt_path.len == 0) {
            // The row is written when the work ends, not while git works.
            entry.preparing = true;
            try out.add(.{ .prepare = index });
            continue;
        }
        const session = actor.session_of(index);
        // The limit that holds the run, and its value: the status text names both.
        const hold: struct { run_module.Held, u32 } = if (run.role == .orchestrator)
            (if (running_orchestrators >= actor.config.orchestrator_slots_max)
                .{ .orchestrator, actor.config.orchestrator_slots_max }
            else
                .{ .none, 0 })
        else if (actor.tree_max(session)) |max|
            (if (actor.running_in(session) >= max) .{ .tree, max } else .{ .none, 0 })
        else if (running_subagents >= actor.config.slots_max)
            .{ .global, actor.config.slots_max }
        else if (actor.running_in(session) >= actor.config.session_slots_max)
            .{ .session, actor.config.session_slots_max }
        else
            .{ .none, 0 };
        const held, const held_max = hold;
        if (held != .none) {
            // Do not reuse a retained ownership check across a wait for a slot.
            entry.retained_ready = false;
            if (run.held != held or run.held_max != held_max) {
                run.held = held;
                run.held_max = held_max;
                try out.add(.{ .persist = index });
            }
            continue;
        }
        if (retained and !entry.retained_ready) {
            entry.preparing = true;
            try out.add(.{ .prepare = index });
            continue;
        }
        entry.retained_ready = false;
        entry.waking_from_wait = .none;
        entry.waking_any_child = false;
        run.held = .none;
        run.held_max = 0;
        run.state = .running;
        run.activity = .requesting;
        // A new process: its focus counters start again.
        run.drift = .none;
        run.drift_level = 0;
        run.started_ms = now_ms;
        run.heard_ms = now_ms;
        run.stalled = false;
        entry.spoke = false;
        entry.tool_running = false;
        entry.tool_bytes = 0;
        run.tool_since_ms = 0;
        long_end(run);
        // Sleep and time in the queue do not count toward the new process's idle period.
        entry.activity_ms = null;
        entry.idle_notice_sent = false;
        entry.tick_ms = now_ms;
        run.attempts += 1;
        if (run.role == .orchestrator) {
            running_orchestrators += 1;
        } else {
            running_subagents += 1;
        }
        try out.add(.{ .persist = index });
        try out.add(.{ .spawn = index });
    }
}

const testing = std.testing;

const Fixture = struct {
    actor: Actor,
    out: Effects = .{},
    now_ms: i64 = 1_000,

    fn init(config: Config) Fixture {
        return .{ .actor = .init(testing.allocator, config) };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.actor.deinit();
    }

    fn admit(
        fixture: *Fixture,
        id: []const u8,
        parent: []const u8,
        fields: struct { worktree: bool = false, group: []const u8 = "", strategy: run_module
            .Strategy = .one_for_all, restart: run_module.Restart = .transient },
    ) !u32 {
        var run: Run = .{
            .worktree = fields.worktree,
            .strategy = fields.strategy,
            .restart = fields.restart,
        };
        errdefer run.deinit(testing.allocator);
        try run.set(testing.allocator, "id", id);
        try run.set(testing.allocator, "parent", parent);
        try run.set(testing.allocator, "group", fields.group);
        run.created_ms = fixture.now_ms;
        fixture.now_ms += 1;
        try fixture.send(.{ .admit = run });
        return fixture.actor.find(id).?;
    }

    fn send(fixture: *Fixture, msg: Msg) !void {
        fixture.out = .{};
        try fixture.actor.receive(msg, fixture.now_ms, &fixture.out);
    }

    fn has(fixture: *const Fixture, effect: Effect) bool {
        for (fixture.out.slice()) |seen| {
            if (std.meta.eql(seen, effect)) return true;
        }
        return false;
    }

    fn state(fixture: *Fixture, index: u32) State {
        return fixture.actor.get(index).state;
    }
};

test "subagents actor: end with tree waits for cleanup apart from state; resume clears asks" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    const b = try f.admit("yw_b", "sup:s1", .{});
    try f.actor.get(a).set(testing.allocator, "wt_path", "/w/yw_a");
    f.actor.get(a).report = .pass;
    f.actor.get(b).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "ok" } } });
    try f.send(.{ .turn_ended = .{ .run = b, .end = .{ .done = "ok" } } });
    try testing.expectEqual(State.done, f.state(a));
    try testing.expectEqual(Cleanup.waiting, f.actor.get(a).cleanup);
    try testing.expectEqualStrings(
        "physical cleanup pending; source acceptance is separate",
        f.actor.get(a).cleanup_why,
    );
    try testing.expectEqual(Cleanup.none, f.actor.get(b).cleanup);
    // A check that waits for approval only sets the why: no ask to the parent is counted.
    try f.send(.{ .cleaned = .{
        .run = a,
        .from = .waiting,
        .cleanup = .waiting,
        .why = "cleanup waits for approval: x",
    } });
    try testing.expectEqualStrings("cleanup waits for approval: x", f.actor.get(a).cleanup_why);
    try testing.expectEqual(@as(u32, 0), f.actor.get(a).cleanup_asks);
    // A check that began before a decision is dropped.
    try f.send(.{ .cleanup_decide = .{ .run = a, .how = .approve } });
    try testing.expectEqualStrings("approved: cleaning up", f.actor.get(a).cleanup_why);
    try f.send(.{ .cleaned = .{
        .run = a,
        .from = .waiting,
        .cleanup = .waiting,
        .why = "cleanup waits for approval: x",
    } });
    try testing.expectEqual(Cleanup.approved, f.actor.get(a).cleanup);
    // A retry spends the asks; keep ends the cleanup.
    try f.send(.{ .cleanup_decide = .{ .run = a, .how = .retry } });
    try testing.expectEqual(run_module.CLEANUP_ASKS, f.actor.get(a).cleanup_asks);
    try f.send(.{ .cleanup_decide = .{ .run = a, .how = .keep } });
    try testing.expectEqual(Cleanup.done, f.actor.get(a).cleanup);
    try testing.expectEqualStrings(
        "kept by you: its worktrees and branches stay",
        f.actor.get(a).cleanup_why,
    );
    try testing.expectEqual(State.done, f.state(a));
    try f.send(.{ .@"resume" = .{ .run = a, .text = "more" } });
    try testing.expectEqual(@as(u32, 0), f.actor.get(a).cleanup_asks);
}

test "subagents actor: a request is admitted, spawned, and its end told" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    try testing.expect(f.has(.{ .spawn = a }));
    try testing.expectEqual(State.running, f.state(a));
    f.actor.get(a).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "## All done\nrest" } } });
    try testing.expectEqual(State.done, f.state(a));
    try testing.expect(f.has(.{ .end_notice = a }));
    try testing.expectEqualStrings("All done", f.actor.get(a).result);
    try testing.expect(!f.actor.get(a).told);
    try f.send(.{ .told = .{ .run = a } });
    try testing.expect(f.actor.get(a).told);
}

test "subagents actor: a tree limit replaces the global and session limits for its tree" {
    const trees = [_]TreeSlots{.{ .root = "s1", .max = 3 }};
    var f = Fixture.init(.{ .slots_max = 1, .session_slots_max = 1, .trees = &trees });
    defer f.deinit();
    const other = try f.admit("yw_o", "sup:s2", .{});
    try testing.expectEqual(State.running, f.state(other));
    // s1's tree runs 3 at once although the global limit is full.
    var ids: [4]u32 = undefined;
    for (&ids, [_][]const u8{
        "yw_1",
        "yw_2",
        "yw_3",
        "yw_4",
    }) |*index, id| index.* = try f.admit(id, "sup:s1", .{});
    for (ids[0..3]) |index| try testing.expectEqual(State.running, f.state(index));
    try testing.expectEqual(State.queued, f.state(ids[3]));
    try testing.expectEqual(run_module.Held.tree, f.actor.get(ids[3]).held);
    // s2 is still held by the global limit.
    const second = try f.admit("yw_p", "sup:s2", .{});
    try testing.expectEqual(run_module.Held.global, f.actor.get(second).held);
}

test "subagents actor: a turn without report is sent back once" {
    var f = Fixture.init(.{ .enforce_done = false });
    defer f.deinit();
    // A task that does not ask for report{} ends with its turn.
    const plain = try f.admit("yw_p", "sup:s1", .{});
    try f.send(.{ .turn_ended = .{ .run = plain, .end = .{ .done = "x" } } });
    try testing.expectEqual(State.done, f.state(plain));
    try testing.expect(!f.has(.{ .nudge_notice = plain }));
    const a = try f.admit("yw_a", "sup:s1", .{});
    try f.actor.get(a).set(testing.allocator, "task", "end with report{}");
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "x" } } });
    try testing.expectEqual(State.running, f.state(a));
    try testing.expect(f.has(.{ .spawn = a }));
    try testing.expectEqualStrings(
        "[ymir report] Your turn ended without report{}. Call " ++
            "report{status, summary, checks} in codemode now (status \"pass\", \"issues\" or " ++
            "\"blocked\"; a pass needs its checks with their exits, unless the run changed no " ++
            "files). Do not redo the work. Then end your turn with a short final answer.",
        f.actor.get(a).resume_text,
    );
    try testing.expect(f.has(.{ .nudge_notice = a }));
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "x" } } });
    try testing.expectEqual(State.done, f.state(a));
}

test "subagents actor: slots hold queued runs, global and per session" {
    var f = Fixture.init(.{ .slots_max = 2, .session_slots_max = 1 });
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    const b = try f.admit("yw_b", "sup:s1", .{});
    try testing.expectEqual(State.queued, f.state(b));
    try testing.expectEqual(run_module.Held.session, f.actor.get(b).held);
    const c = try f.admit("yw_c", "sup:s2", .{});
    try testing.expectEqual(State.running, f.state(c));
    const d = try f.admit("yw_d", "sup:s3", .{});
    try testing.expectEqual(run_module.Held.global, f.actor.get(d).held);
    try f.send(.{ .cancel = .{ .run = a } });
    try testing.expect(f.has(.{ .kill = a }));
    try testing.expect(f.has(.{ .spawn = b }));
    try testing.expectEqual(State.running, f.state(b));
    try testing.expectEqual(State.queued, f.state(d));
}

test "subagents actor: a worktree is prepared before the run takes a slot" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{ .worktree = true });
    try testing.expect(f.has(.{ .prepare = a }));
    try testing.expect(!f.has(.{ .spawn = a }));
    try f.send(.tick);
    try testing.expect(!f.has(.{ .prepare = a }));
    try f.send(.{ .prepared = .{
        .run = a,
        .outcome = .{ .ready = .{ .path = "/w/yw_a", .branch = "ymir/yw_a" } },
    } });
    try testing.expect(f.has(.{ .spawn = a }));
    try testing.expectEqualStrings("/w/yw_a", f.actor.get(a).wt_path);
    const b = try f.admit("yw_b", "sup:s1", .{ .worktree = true });
    try f.send(.{ .prepared = .{ .run = b, .outcome = .{ .failed = "git failed" } } });
    try testing.expectEqual(State.failed, f.state(b));
    try testing.expectEqual(EndCause.start, f.actor.get(b).cause);
}

test "subagents actor: sleep has no process and each wait kind wakes" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const p = try f.admit("yw_p", "sup:s1", .{});
    const c = try f.admit("yw_c", "yw_p", .{});
    // message from one sender
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .message, .arg = "yw_c" } },
    } });
    try testing.expectEqual(State.sleeping, f.state(p));
    try f.send(.{ .mail = .{ .run = p, .sender = "yw_x" } });
    try testing.expectEqual(State.sleeping, f.state(p));
    try f.send(.{ .mail = .{ .run = p, .sender = "yw_c" } });
    try testing.expect(f.has(.{ .spawn = p }));
    // The new runner's prompt says what woke the run.
    try testing.expectEqualStrings("[ymir wake] a message came", f.actor.get(p).resume_text);
    try testing.expect(!f.actor.get(p).resume_task);
    // reply to call 42
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .reply, .arg = "42" } },
    } });
    try f.send(.{ .mail = .{ .run = p, .sender = "yw_c", .reply_to = 41 } });
    try testing.expectEqual(State.sleeping, f.state(p));
    try f.send(.{ .mail = .{ .run = p, .sender = "yw_c", .reply_to = 42 } });
    try testing.expectEqual(State.running, f.state(p));
    try testing.expectEqualStrings(
        "[ymir wake] the answer to your call #42 came",
        f.actor.get(p).resume_text,
    );
    // timer
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .timer, .until_ms = f.now_ms + 50 } },
    } });
    try f.send(.tick);
    try testing.expectEqual(State.sleeping, f.state(p));
    f.now_ms += 50;
    try f.send(.tick);
    try testing.expectEqual(State.running, f.state(p));
    try testing.expectEqualStrings("[ymir wake] the time came", f.actor.get(p).resume_text);
    // subagent: wakes only when the end is told, not when it happens
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .subagent, .arg = "yw_c" } },
    } });
    f.actor.get(c).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "ok" } } });
    try testing.expectEqual(State.sleeping, f.state(p));
    try f.send(.{ .told = .{ .run = c } });
    try testing.expectEqual(State.running, f.state(p));
    try testing.expectEqualStrings("[ymir wake] yw_c ended", f.actor.get(p).resume_text);
    // children: none live, wakes at once
    try f.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{ .kind = .children } } } });
    try testing.expectEqual(State.running, f.state(p));
    try testing.expectEqualStrings(
        "[ymir wake] all your subagents ended",
        f.actor.get(p).resume_text,
    );
    // time limit: the wait's kind and argument, and the state of the run it names
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .message, .arg = "yw_c", .until_ms = f.now_ms + 10 } },
    } });
    f.now_ms += 10;
    try f.send(.tick);
    try testing.expectEqualStrings(
        "[ymir wake] waited until the time limit (message yw_c); yw_c is done",
        f.actor.get(p).resume_text,
    );
    // a reply wait names a call, not a run: no state
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .reply, .arg = "42", .until_ms = f.now_ms + 10 } },
    } });
    f.now_ms += 10;
    try f.send(.tick);
    try testing.expectEqualStrings(
        "[ymir wake] waited until the time limit (reply 42)",
        f.actor.get(p).resume_text,
    );
    // paused: a tick never wakes it, only a resume
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .paused, .until_ms = 1 } },
    } });
    try f.send(.tick);
    try testing.expectEqual(State.sleeping, f.state(p));
    try f.send(.{ .@"resume" = .{ .run = p, .text = "go on" } });
    try testing.expectEqual(State.running, f.state(p));
    try testing.expect(f.actor.get(p).resume_task);
}

test "subagents actor: overload resumes twice and the third failure tells the parent" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    for ([_]i64{ 30_000, 120_000 }, 0..) |delay_ms, count| {
        try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .failed = .{ .cause = .overload } } } });
        try testing.expectEqual(State.failed, f.state(a));
        try testing.expect(!f.has(.{ .end_notice = a }));
        try testing.expectEqual(count, f.actor.get(a).restarts);
        f.now_ms += delay_ms - 1;
        try f.send(.tick);
        try testing.expect(!f.has(.{ .spawn = a }));
        f.now_ms += 1;
        try f.send(.tick);
        try testing.expect(f.has(.{ .spawn = a }));
        try testing.expectEqual(State.running, f.state(a));
        try testing.expectEqualStrings(RETRY_TEXT, f.actor.get(a).resume_text);
    }
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .failed = .{
        .cause = .overload,
        .@"error" = "HTTP 529",
    } } } });
    try testing.expectEqual(State.failed, f.state(a));
    try testing.expect(f.has(.{ .end_notice = a }));
    const b = try f.admit("yw_b", "sup:s1", .{});
    try f.send(.{ .turn_ended = .{ .run = b, .end = .{ .failed = .{
        .cause = .quota,
        .@"error" = "HTTP 429: usage limit",
    } } } });
    try testing.expectEqual(State.failed, f.state(b));
    try testing.expectEqual(EndCause.quota, f.actor.get(b).cause);
    try testing.expectEqualStrings("HTTP 429: usage limit", f.actor.get(b).@"error");
}

test "subagents actor: a changed login file advances the retry but a stale file does not" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const index = try f.admit("yw_login", "sup:s1", .{});
    try f.send(.{ .turn_ended = .{ .run = index, .end = .{ .failed = .{ .cause = .login } } } });
    const subagent = f.actor.get(index);
    try testing.expectEqual(f.now_ms + 30_000, subagent.retry_at);
    f.actor.login_at_ms = f.now_ms - 1;
    f.now_ms += 1;
    try f.send(.tick);
    try testing.expectEqual(.failed, subagent.state);
    f.actor.login_at_ms = f.now_ms;
    try f.send(.tick);
    try testing.expectEqual(.running, subagent.state);
    try testing.expectEqual(1, subagent.retries.counts[@backingInt(EndCause.login)]);
    try f.send(.{ .turn_ended = .{ .run = index, .end = .{ .done = "ok" } } });
    try testing.expectEqual(run_module.Retries{}, subagent.retries);
}

test "subagents actor: active time adds the ticks of every attempt, at most 10 s per tick" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const index = try f.admit("yw_active", "sup:s1", .{});
    const run = f.actor.get(index);
    try testing.expectEqual(.running, run.state);
    f.now_ms += 4_000;
    try f.send(.tick);
    try testing.expectEqual(4_000, run.active_ms);
    f.now_ms += 60_000;
    try f.send(.tick);
    try testing.expectEqual(14_000, run.active_ms);
    try f.send(.{ .turn_ended = .{ .run = index, .end = .{ .failed = .{ .cause = .connection } } } });
    f.now_ms = run.retry_at;
    try f.send(.tick);
    try testing.expectEqual(.running, run.state);
    try testing.expectEqual(14_000, run.active_ms);
    f.now_ms += 2_000;
    try f.send(.tick);
    try testing.expectEqual(16_000, run.active_ms);
}

test "subagents actor: host loss spends its own retries and does not spend the crash window" {
    var f = Fixture.init(.{ .restart_max = 0 });
    defer f.deinit();
    const index = try f.admit("yw_host", "sup:s1", .{});
    const exited: Msg = .{ .exited = .{ .run = index, .why = run_module.HOST_GONE } };
    for (0..2) |_| {
        try f.send(exited);
        try testing.expectEqual(State.running, f.state(index));
        try testing.expect(!f.has(.{ .end_notice = index }));
    }
    try f.send(exited);
    try testing.expectEqual(State.died, f.state(index));
    try testing.expectEqual(0, f.actor.get(index).window_n);
    try testing.expect(f.has(.{ .end_notice = index }));
}

test "subagents actor: a temporary run does not resume after a transient failure" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const index = try f.admit("yw_temp", "sup:s1", .{ .restart = .temporary });
    try f.send(.{ .turn_ended = .{ .run = index, .end = .{ .failed = .{ .cause = .start } } } });
    try testing.expectEqual(.failed, f.state(index));
    try testing.expect(f.has(.{ .end_notice = index }));
    f.now_ms += 60_000;
    try f.send(.tick);
    try testing.expect(!f.has(.{ .spawn = index }));
}

test "subagents actor: a dead agent is resumed within its restart window" {
    var f = Fixture.init(.{ .restart_max = 2, .restart_window_ms = 1000 });
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    try f.send(.{ .exited = .{ .run = a } });
    try f.send(.{ .exited = .{ .run = a } });
    try testing.expectEqual(State.running, f.state(a));
    try f.send(.{ .exited = .{ .run = a } });
    try testing.expectEqual(State.died, f.state(a));
    const b = try f.admit("yw_b", "sup:s1", .{ .restart = .temporary });
    try f.send(.{ .exited = .{ .run = b } });
    try testing.expectEqual(State.died, f.state(b));
    try testing.expect(f.has(.{ .end_notice = b }));
}

test "subagents actor: a death takes its cause from its exit text, else crash" {
    var f = Fixture.init(.{ .restart_max = 0 });
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    try f.send(.{ .exited = .{ .run = a } });
    try testing.expectEqual(EndCause.crash, f.actor.get(a).cause);
    const b = try f.admit("yw_b", "sup:s1", .{});
    try f.send(.{ .exited = .{
        .run = b,
        .code = 0,
        .why = "killed by signal 9 · connection reset by peer",
    } });
    try testing.expectEqual(EndCause.connection, f.actor.get(b).cause);
    try testing.expectEqualStrings(
        "the agent exited (code 0) before finishing: killed by signal 9 · connection reset by peer",
        f.actor.get(b).@"error",
    );
    const c = try f.admit("yw_c", "sup:s1", .{});
    try f.send(.{ .exited = .{ .run = c, .why = "tool call panicked" } });
    try testing.expectEqual(EndCause.crash, f.actor.get(c).cause);
}

test "subagents actor: tree links and group strategies" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const p = try f.admit("yw_p", "sup:s1", .{});
    const c1 = try f.admit("yw_c1", "yw_p", .{});
    const g = try f.admit("yw_g", "yw_c1", .{});
    try testing.expectEqualStrings("s1", f.actor.session_of(g));
    try f.send(.{ .cancel = .{ .run = p } });
    try testing.expectEqual(State.cancelled, f.state(c1));
    try testing.expectEqual(State.cancelled, f.state(g));
    try testing.expect(f.has(.{ .kill = g }));

    const q = try f.admit("yw_q", "sup:s1", .{});
    _ = q;
    const r1 = try f.admit("yw_r1", "yw_q", .{ .group = "g", .strategy = .rest_for_one });
    const r2 = try f.admit("yw_r2", "yw_q", .{ .group = "g", .strategy = .rest_for_one });
    const r3 = try f.admit("yw_r3", "yw_q", .{ .group = "g", .strategy = .rest_for_one });
    try f.send(.{ .turn_ended = .{ .run = r2, .end = .{ .failed = .{ .cause = .tool } } } });
    try testing.expectEqual(State.running, f.state(r1));
    try testing.expectEqual(State.cancelled, f.state(r3));

    const s1 = try f.admit("yw_s1", "yw_q", .{ .group = "h" });
    const s2 = try f.admit("yw_s2", "yw_q", .{ .group = "h" });
    f.actor.get(s1).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = s1, .end = .{ .done = "ok" } } });
    try testing.expectEqual(State.running, f.state(s2));
    const s3 = try f.admit("yw_s3", "yw_q", .{ .group = "h" });
    try f.send(.{ .exited = .{ .run = s3 } });
    try testing.expectEqual(State.running, f.state(s2));
    const refusal: Msg = .{ .turn_ended = .{
        .run = s3,
        .end = .{ .failed = .{ .cause = .login } },
    } };
    for ([_]i64{ 30_000, 120_000 }) |delay| {
        try f.send(refusal);
        try testing.expectEqual(State.running, f.state(s2));
        f.now_ms += delay;
        try f.send(.tick);
    }
    try f.send(refusal);
    try testing.expectEqual(State.cancelled, f.state(s2));
}

// no reference test: the reference cancels the children of any abnormal end
// (src/subagent_host/scheduler.odin:844 at a0301b53d). User decision 2026-12-03: a failed or
// dead parent keeps its children; only a cancel takes the subtree down.
test "subagents actor: a parent's failure or death leaves its children running; a cancel does not" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const p = try f.admit("yw_p", "sup:s1", .{});
    const c = try f.admit("yw_c", "yw_p", .{});
    const g = try f.admit("yw_g", "yw_c", .{});
    try f.send(.{ .turn_ended = .{ .run = p, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (56) Recv failure",
    } } } });
    try testing.expectEqual(State.failed, f.state(p));
    try testing.expect(f.has(.{ .end_notice = p }));
    try testing.expectEqual(State.running, f.state(c));
    try testing.expectEqual(State.running, f.state(g));
    try testing.expect(!f.has(.{ .kill = c }));
    // A parent whose agent died for good keeps its child too.
    const q = try f.admit("yw_q", "sup:s1", .{ .restart = .temporary });
    const d = try f.admit("yw_d", "yw_q", .{});
    try f.send(.{ .exited = .{ .run = q } });
    try testing.expectEqual(State.died, f.state(q));
    try testing.expectEqual(State.running, f.state(d));
    // An explicit cancel of the ended parent still takes its subtree down.
    try f.send(.{ .cancel = .{ .run = p } });
    try testing.expectEqual(State.failed, f.state(p));
    try testing.expectEqual(State.cancelled, f.state(c));
    try testing.expectEqual(State.cancelled, f.state(g));
    try testing.expect(f.has(.{ .kill = c }));
    try testing.expect(f.has(.{ .kill = g }));
    try testing.expectEqual(State.running, f.state(d));
}

test "subagents actor: a terminally failed workflow cancels its live children" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const wf = try f.admit("yw_wf", "sup:s1", .{});
    f.actor.get(wf).role = .workflow;
    const c = try f.admit("yw_wc", "yw_wf", .{});
    try f.send(.{ .turn_ended = .{ .run = wf, .end = .{ .failed = .{
        .cause = .other,
        .@"error" = "workflow step refused",
    } } } });
    try testing.expectEqual(State.failed, f.state(wf));
    try testing.expectEqual(State.cancelled, f.state(c));
    try testing.expect(f.has(.{ .kill = c }));
}

// reference: src/subagent_host/actor.odin:298 (a0301b53d): Msg_Resume starts any ended run
// again; src/subagent_host/resume_lifetime_test.odin:20 resumes a failed run.
test "subagents actor: a resume runs a failed run again, in its retry wait and after its end" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .failed = .{
        .cause = .connection,
        .@"error" = "curl: (52) Empty reply from server",
    } } } });
    try testing.expectEqual(State.failed, f.state(a));
    try testing.expect(f.actor.get(a).retry_at != 0);
    try f.send(.{ .@"resume" = .{ .run = a, .text = "go on" } });
    try testing.expect(f.has(.{ .spawn = a }));
    try testing.expectEqual(State.running, f.state(a));
    try testing.expectEqual(@as(i64, 0), f.actor.get(a).retry_at);
    try testing.expectEqualStrings("go on", f.actor.get(a).resume_text);
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (56) Recv failure",
    } } } });
    try testing.expectEqual(State.failed, f.state(a));
    try testing.expect(f.has(.{ .end_notice = a }));
    try f.send(.{ .@"resume" = .{ .run = a, .text = "go on again" } });
    try testing.expect(f.has(.{ .spawn = a }));
    try testing.expectEqual(State.running, f.state(a));
    try testing.expectEqualStrings("go on again", f.actor.get(a).resume_text);
}

// reference: src/subagent_host/actor.odin:304 (a done run resumes only with something to do),
// :243 and :330 (a resume with no text goes on with RESUME_TEXT and the note).
test "subagents actor: a resume with no text runs a failed run on; a done run stays done" {
    var f = Fixture.init(.{});
    defer f.deinit();
    const a = try f.admit("yw_a", "sup:s1", .{});
    try f.send(.{ .turn_ended = .{ .run = a, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (56) Recv failure",
    } } } });
    try f.send(.{ .cancel = .{ .run = a, .reason = "stop" } });
    try testing.expect(f.state(a).terminal());
    try f.send(.{ .@"resume" = .{ .run = a, .text = "" } });
    try testing.expect(f.has(.{ .spawn = a }));
    try testing.expectEqual(State.running, f.state(a));
    try testing.expectEqualStrings(RETRY_TEXT, f.actor.get(a).resume_text);
    try testing.expect(!f.actor.get(a).resume_task);

    const d = try f.admit("yw_d", "sup:s1", .{});
    f.actor.get(d).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = d, .end = .{ .done = "ok" } } });
    try testing.expectEqual(State.done, f.state(d));
    try f.send(.{ .@"resume" = .{ .run = d, .text = "" } });
    try testing.expect(!f.has(.{ .spawn = d }));
    try testing.expectEqual(State.done, f.state(d));
}

test "subagents actor: the context of a run is its last single model call, not the sum" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const w = try f.admit("yw_w", "sup:s1", .{});
    try f.send(.{ .usage = .{
        .run = w,
        .call = .{ .input = 100, .cache_read = 50_000, .output = 900, .calls = 1 },
    } });
    try f.send(.{ .usage = .{
        .run = w,
        .call = .{ .input = 200, .cache_read = 60_000, .cache_write = 300, .output = 700, .calls = 1 },
    } });
    try testing.expectEqual(@as(i64, 61_200), f.actor.get(w).context_tokens);
    try testing.expectEqual(@as(i64, 110_000), f.actor.get(w).cache_read);
    // A sum of two calls adds to the totals and keeps the last single call's context.
    try f.send(.{ .usage = .{ .run = w, .call = .{ .input = 500_000, .calls = 2 } } });
    try testing.expectEqual(@as(i64, 61_200), f.actor.get(w).context_tokens);
    try testing.expectEqual(@as(i64, 500_300), f.actor.get(w).input);
}

test "subagents actor: usage adds to the run and its tree; a limit stops or holds a run" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const p = try f.admit("yw_p", "sup:s1", .{});
    const c = try f.admit("yw_c", "yw_p", .{});
    const other = try f.admit("yw_o", "sup:s2", .{});
    try f.send(.{ .usage = .{
        .run = c,
        .call = .{ .input = 10, .output = 2, .cost = 0.5, .calls = 1 },
    } });
    try testing.expect(f.has(.{ .usage = .{ .run = c, .point = .call } }));
    try f.send(.{ .usage = .{ .run = p, .call = .{ .input = 1, .calls = 1 } } });
    try f.send(.{ .usage = .{ .run = other, .call = .{ .input = 100, .calls = 1 } } });
    try testing.expectEqual(@as(i64, 10), f.actor.get(c).input);
    try testing.expectEqual(@as(i64, 11), f.actor.tree_usage(c).input);
    try testing.expectEqual(@as(u32, 2), f.actor.tree_usage(p).calls);
    try testing.expectApproxEqAbs(@as(f64, 0.5), f.actor.tree_usage(p).cost, 1e-12);
    // Hold: no process, it sleeps until a resume.
    try f.send(.{ .limit = .{ .run = c, .act = .hold, .reason = "over 1 USD" } });
    try testing.expect(f.has(.{ .kill = c }));
    try testing.expectEqual(State.sleeping, f.state(c));
    try testing.expectEqual(WaitKind.limit, f.actor.get(c).wait_kind);
    try testing.expectEqualStrings("over 1 USD", f.actor.get(c).@"error");
    try f.send(.tick);
    try testing.expectEqual(State.sleeping, f.state(c));
    try testing.expect(!f.has(.{ .usage = .{ .run = c, .point = .hold } }));
    // The re-check: after its time the plugins are asked again, once per period.
    f.now_ms += f.actor.config.limit_recheck_ms;
    try f.send(.tick);
    try testing.expect(f.has(.{ .usage = .{ .run = c, .point = .hold } }));
    try testing.expectEqual(State.sleeping, f.state(c));
    try f.send(.tick);
    try testing.expect(!f.has(.{ .usage = .{ .run = c, .point = .hold } }));
    // A later `continue` releases the hold: the run goes on with no user resume.
    try f.send(.{ .limit = .{ .run = c, .act = .release, .reason = "" } });
    try testing.expectEqual(State.running, f.state(c));
    try testing.expectEqualStrings("", f.actor.get(c).@"error");
    try testing.expect(std.mem.startsWith(u8, f.actor.get(c).resume_text, WAKE_PREFIX));
    // A release of a run that no limit holds changes nothing.
    try f.send(.{ .limit = .{ .run = c, .act = .release, .reason = "" } });
    try testing.expectEqual(State.running, f.state(c));
    // A user resume ends a hold too.
    try f.send(.{ .limit = .{ .run = c, .act = .hold, .reason = "over 1 USD" } });
    try testing.expectEqual(State.sleeping, f.state(c));
    try f.send(.{ .@"resume" = .{ .run = c, .text = "go on" } });
    try testing.expectEqual(State.running, f.state(c));
    // Stop: cancelled with cause limit, and a usage event for the end.
    try f.send(.{ .limit = .{ .run = c, .act = .stop, .reason = "over 2 USD" } });
    try testing.expectEqual(State.cancelled, f.state(c));
    try testing.expectEqual(EndCause.limit, f.actor.get(c).cause);
    try testing.expectEqualStrings("over 2 USD", f.actor.get(c).@"error");
    try testing.expect(f.has(.{ .usage = .{ .run = c, .point = .end } }));
    // A decision on an ended run changes nothing.
    try f.send(.{ .limit = .{ .run = c, .act = .hold, .reason = "late" } });
    try testing.expectEqual(State.cancelled, f.state(c));
}

// reference: src/subagent_host/actor_test.odin:262
test "subagents actor: a silent agent fails; one that went quiet is stalled and told once" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try f.admit("yw_silent", "sup:s1", .{});
    const started = f.actor.get(w).started_ms;
    f.now_ms = started + STALL_MS - 1;
    try f.send(.tick);
    try testing.expectEqual(State.running, f.state(w)); // not yet
    f.now_ms = started + STALL_MS + 1;
    try f.send(.tick);
    try testing.expectEqual(State.failed, f.state(w));
    try testing.expect(std.mem.find(u8, f.actor.get(w).@"error", "never answered") != null);
    try testing.expect(f.has(.{ .kill = w }));

    const q = try f.admit("yw_quiet", "sup:s1", .{});
    const heard_at = f.actor.get(q).started_ms + 1000;
    f.now_ms = heard_at;
    try f.send(.{ .activity = .{ .run = q, .tool = false } });
    var told: u32 = 0;
    for ([_]i64{ heard_at + STALL_MS + 1, heard_at + STALL_MS + 60_000 }) |at| {
        f.now_ms = at;
        try f.send(.tick);
        if (f.has(.{ .stall_notice = q })) told += 1;
    }
    try testing.expectEqual(State.running, f.state(q));
    try testing.expect(f.actor.get(q).stalled);
    try testing.expectEqual(1, told);
}

// reference: src/subagent_host/actor_test.odin:370
test "subagents actor: a long tool is not a stall; silence after its end is" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try f.admit("yw_tool", "sup:s1", .{});
    f.now_ms = 2000;
    try f.send(.{ .activity = .{ .run = w, .tool = true } });
    var told: u32 = 0;
    for ([_]i64{ 2000 + STALL_MS + 1, 2000 + 3 * STALL_MS }) |at| {
        f.now_ms = at;
        try f.send(.tick);
        if (f.has(.{ .stall_notice = w })) told += 1;
    }
    try testing.expectEqual(0, told);
    try testing.expect(!f.actor.get(w).stalled);
    try testing.expectEqual(State.running, f.state(w));
    f.now_ms = 2000 + 3 * STALL_MS;
    try f.send(.{ .activity = .{ .run = w, .tool = false } });
    f.now_ms = 2000 + 4 * STALL_MS + 1;
    try f.send(.tick);
    try testing.expect(f.actor.get(w).stalled); // silence after the tool's end is a stall
}

// reference: src/subagent_host/actor_test.odin:237
test "subagents actor: a quiet run is stalled; its next line clears it" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try f.admit("yw_ctl", "sup:s1", .{});
    const started = f.actor.get(w).started_ms;
    f.now_ms = started + 20;
    try f.send(.{ .activity = .{ .run = w, .tool = false } });
    f.now_ms = started + STALL_MS + 30;
    try f.send(.tick);
    try testing.expect(f.actor.get(w).stalled);
    f.now_ms = started + STALL_MS + 40;
    try f.send(.{ .usage = .{ .run = w, .call = .{ .calls = 1 } } });
    try testing.expect(f.has(.{ .persist = w }));
    try f.send(.tick);
    try testing.expect(!f.actor.get(w).stalled);
    try testing.expectEqual(State.running, f.state(w));
    try testing.expectEqualStrings("", f.actor.get(w).@"error");
}

/// A running run whose bash call began at 2000 and became long running at
/// 2000 + LONG_RUNNING_MS (now).
fn long_run(f: *Fixture, id: []const u8) !u32 {
    const w = try f.admit(id, "sup:s1", .{});
    f.now_ms = 2000;
    const call = "zig build test";
    try f.send(.{ .activity = .{ .run = w, .tool = true, .name = "bash", .call = call } });
    f.now_ms = 2000 + LONG_RUNNING_MS;
    try f.send(.tick);
    try testing.expect(f.actor.get(w).long_running);
    return w;
}

/// Sends each due check with the CPU sample `cpu(n)` until `until_ms`; counts the notices.
fn long_checks_until(f: *Fixture, w: u32, until_ms: i64, cpu_step: u64) !u32 {
    var notices: u32 = 0;
    var cpu: u64 = 7;
    for (0..100) |_| {
        const next = f.actor.entries.items[w].long_next_ms;
        if (next > until_ms) break;
        f.now_ms = next;
        cpu += cpu_step;
        try f.send(.{ .long_sample = .{ .run = w, .cpu = cpu } });
        if (f.has(.{ .long_notice = w })) notices += 1;
    }
    return notices;
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents actor: a tool call past its limit is long running; another call ends it" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try f.admit("yw_long", "sup:s1", .{});
    const call: Activity = .{ .run = w, .tool = true, .name = "bash", .call = "zig build test" };
    f.now_ms = 2000;
    try f.send(.{ .activity = call });
    f.now_ms = 2000 + LONG_RUNNING_MS - 1;
    try f.send(.tick);
    try testing.expect(!f.actor.get(w).long_running);
    try testing.expect(!f.actor.long_due(w, f.now_ms));
    // A new snapshot of the same call keeps its start.
    var more = call;
    more.bytes = 10;
    try f.send(.{ .activity = more });
    f.now_ms = 2000 + LONG_RUNNING_MS;
    try f.send(.tick);
    const run = f.actor.get(w);
    try testing.expect(run.long_running);
    try testing.expect(f.has(.{ .persist = w }));
    try testing.expectEqualStrings("bash", run.tool_name);
    try testing.expectEqualStrings("zig build test", run.tool_call);
    try testing.expectEqual(2000, run.tool_since_ms);
    try testing.expectEqual(run_module.LongCheck.none, run.long_check);
    try testing.expect(f.actor.long_due(w, f.now_ms));
    // Another call ends the state and starts its own time.
    try f.send(.{ .activity = .{ .run = w, .tool = true, .name = "bash", .call = "ls" } });
    try testing.expect(!f.actor.get(w).long_running);
    try testing.expectEqual(f.now_ms, f.actor.get(w).tool_since_ms);
    try testing.expect(!f.actor.long_due(w, f.now_ms));
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents actor: a long call whose tool tree uses CPU shows progress; checks get denser" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try long_run(&f, "yw_cpu");
    const run = f.actor.get(w);
    try f.send(.{ .long_sample = .{ .run = w, .cpu = 100 } });
    // The first sample is the baseline of the CPU.
    try testing.expectEqual(run_module.LongCheck.none, run.long_check);
    try testing.expectEqual(f.now_ms + LONG_CHECK_FIRST_MS, f.actor.entries.items[w].long_next_ms);
    f.now_ms += LONG_CHECK_FIRST_MS;
    try f.send(.{ .long_sample = .{ .run = w, .cpu = 150 } });
    try testing.expectEqual(run_module.LongCheck.progress, run.long_check);
    try testing.expectEqual(f.now_ms, run.long_progress_ms);
    try testing.expect(f.has(.{ .persist = w }));
    const half = @divExact(LONG_CHECK_FIRST_MS, 2);
    try testing.expectEqual(f.now_ms + half, f.actor.entries.items[w].long_next_ms);
    f.now_ms += half;
    try f.send(.{ .long_sample = .{ .run = w, .cpu = 150 } });
    try testing.expectEqual(run_module.LongCheck.no_progress, run.long_check);
    try testing.expectEqual(f.now_ms - half, run.long_progress_ms);
    // The interval stops at its floor.
    _ = try long_checks_until(&f, w, f.now_ms + 10 * LONG_CHECK_MIN_MS, 1);
    const entry = &f.actor.entries.items[w];
    try testing.expectEqual(f.now_ms + LONG_CHECK_MIN_MS, entry.long_next_ms);
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents actor: a long call whose output grows shows progress" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try long_run(&f, "yw_out");
    const run = f.actor.get(w);
    try f.send(.{ .long_sample = .{ .run = w, .cpu = null } });
    try testing.expectEqual(run_module.LongCheck.none, run.long_check);
    f.now_ms += 60_000;
    try f.send(.{ .activity = .{
        .run = w,
        .tool = true,
        .name = "bash",
        .call = "zig build test",
        .bytes = 4096,
    } });
    try testing.expect(run.long_running); // the same call
    f.now_ms = f.actor.entries.items[w].long_next_ms;
    try f.send(.{ .long_sample = .{ .run = w, .cpu = null } });
    try testing.expectEqual(run_module.LongCheck.progress, run.long_check);
    try testing.expectEqual(f.now_ms, run.long_progress_ms);
    f.now_ms = f.actor.entries.items[w].long_next_ms;
    try f.send(.{ .long_sample = .{ .run = w, .cpu = null } });
    try testing.expectEqual(run_module.LongCheck.no_progress, run.long_check);
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents actor: a long call that names a wait is waiting, never told" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try long_run(&f, "yw_wait");
    try f.send(.{ .activity = .{
        .run = w,
        .tool = true,
        .name = "bash",
        .call = "zig build test",
        .wait = .slot,
    } });
    const start = f.now_ms;
    try testing.expectEqual(0, try long_checks_until(&f, w, start + 3 * LONG_QUIET_MS, 0));
    try testing.expectEqual(run_module.LongCheck.waiting, f.actor.get(w).long_check);
    try testing.expectEqual(run_module.LongWait.slot, f.actor.get(w).long_wait);
    try testing.expectEqual(f.now_ms, f.actor.get(w).long_progress_ms);
    // A run with a running child waits for a subagent.
    const p = try long_run(&f, "yw_parent");
    const c = try f.admit("yw_child", "yw_parent", .{});
    try testing.expectEqual(State.running, f.state(c));
    try testing.expectEqual(0, try long_checks_until(&f, p, f.now_ms + 3 * LONG_QUIET_MS, 0));
    try testing.expectEqual(run_module.LongCheck.waiting, f.actor.get(p).long_check);
    try testing.expectEqual(run_module.LongWait.subagent, f.actor.get(p).long_wait);
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents actor: a live disk wait never fires the notice; its end re-arms it" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try long_run(&f, "yw_disk");
    const activity: Activity = .{
        .run = w,
        .tool = true,
        .name = "bash",
        .call = "zig build test",
        .wait = .disk,
    };
    try f.send(.{ .activity = activity });
    try testing.expectEqual(0, try long_checks_until(&f, w, f.now_ms + 3 * LONG_QUIET_MS, 0));
    try testing.expectEqual(run_module.LongCheck.waiting, f.actor.get(w).long_check);
    try testing.expectEqual(run_module.LongWait.disk, f.actor.get(w).long_wait);
    // Other output ends the wait: the same call with no progress is told once.
    var cleared = activity;
    cleared.wait = .none;
    try f.send(.{ .activity = cleared });
    try testing.expect(f.actor.get(w).long_running);
    try testing.expectEqual(1, try long_checks_until(&f, w, f.now_ms + 3 * LONG_QUIET_MS, 0));
    try testing.expectEqual(run_module.LongCheck.no_progress, f.actor.get(w).long_check);
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents actor: a long call with no progress is told once, with the evidence" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try long_run(&f, "yw_hung");
    const start = f.now_ms;
    var notices: u32 = 0;
    for (0..100) |_| {
        const next = f.actor.entries.items[w].long_next_ms;
        if (next > start + 3 * LONG_QUIET_MS) break;
        f.now_ms = next;
        try f.send(.{ .long_sample = .{ .run = w, .cpu = 7 } });
        if (!f.has(.{ .long_notice = w })) continue;
        notices += 1;
        try testing.expectEqual(start + LONG_QUIET_MS, f.now_ms);
        const text = try f.actor.long_notice_text(testing.allocator, w, f.now_ms);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("[ymir] subagent yw_hung shows no progress in one long " ++
            "tool call (bash: zig build test, 15 min): CPU 0 for 10 min, no output for 10 min, " ++
            "no wait reason: check on it (subagent.status{id=\"yw_hung\"}), steer it " ++
            "(msg{to=\"yw_hung\", text=\"...\"}) or cancel it " ++
            "(subagent.cancel{id=\"yw_hung\"}).", text);
    }
    try testing.expectEqual(1, notices);
    try testing.expectEqual(run_module.LongCheck.no_progress, f.actor.get(w).long_check);
    // A call with no child process says that its CPU is not measured.
    const q = try long_run(&f, "yw_nochild");
    const text = try f.actor.long_notice_text(testing.allocator, q, f.now_ms + LONG_QUIET_MS);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, ": CPU not measured, no output for 10 min") != null);
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents actor: a long call that keeps progress is never told" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try long_run(&f, "yw_busy");
    try testing.expectEqual(0, try long_checks_until(&f, w, f.now_ms + 6 * LONG_QUIET_MS, 3));
    try testing.expectEqual(run_module.LongCheck.progress, f.actor.get(w).long_check);
    try testing.expect(f.actor.get(w).long_running);
    try testing.expect(!f.actor.get(w).stalled);
}

test "subagents actor: a paused or limit-stopped parent keeps 2 live children and their branches" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const p = try f.admit("yw_p", "sup:s1", .{});
    const c1 = try f.admit("yw_c1", "yw_p", .{});
    const c2 = try f.admit("yw_c2", "yw_p", .{});
    try f.actor.get(p).set(testing.allocator, "wt_path", "/w/yw_p");
    try f.actor.get(p).set(testing.allocator, "wt_branch", "ymir/yw_p");
    try f.actor.get(c1).set(testing.allocator, "wt_path", "/w/yw_c1");
    try f.actor.get(c1).set(testing.allocator, "wt_branch", "ymir/yw_c1");
    try f.actor.get(c2).set(testing.allocator, "wt_path", "/w/yw_c2");
    try f.actor.get(c2).set(testing.allocator, "wt_branch", "ymir/yw_c2");

    // Pause puts the parent to sleeping with its WIP kept; both children keep running.
    try f.send(.{ .pause = .{ .run = p } });
    try testing.expect(f.has(.{ .kill = p }));
    try testing.expectEqual(State.sleeping, f.state(p));
    try testing.expectEqual(WaitKind.paused, f.actor.get(p).wait_kind);
    try testing.expectEqual(Cleanup.none, f.actor.get(p).cleanup);
    try testing.expectEqualStrings("ymir/yw_p", f.actor.get(p).wt_branch);
    try testing.expectEqual(State.running, f.state(c1));
    try testing.expectEqual(State.running, f.state(c2));
    try testing.expectEqualStrings("ymir/yw_c1", f.actor.get(c1).wt_branch);
    try testing.expectEqualStrings("ymir/yw_c2", f.actor.get(c2).wt_branch);
    try testing.expect(!f.has(.{ .kill = c1 }));
    try testing.expect(!f.has(.{ .kill = c2 }));

    // Resume, then a quota/limit hold sleeps the parent with its WIP and children intact.
    try f.send(.{ .@"resume" = .{ .run = p, .text = "slot free" } });
    try testing.expectEqual(State.running, f.state(p));
    try f.send(.{ .limit = .{ .run = p, .act = .hold, .reason = "quota hold" } });
    try testing.expectEqual(State.sleeping, f.state(p));
    try testing.expectEqual(WaitKind.limit, f.actor.get(p).wait_kind);
    try testing.expectEqual(Cleanup.none, f.actor.get(p).cleanup);
    try testing.expectEqual(State.running, f.state(c1));
    try testing.expectEqual(State.running, f.state(c2));

    // A limit stop (not an explicit user/owner cancel) never cascades to children.
    try f.send(.{ .@"resume" = .{ .run = p, .text = "go on" } });
    try f.send(.{ .limit = .{ .run = p, .act = .stop, .reason = "quota cap" } });
    try testing.expectEqual(State.cancelled, f.state(p));
    try testing.expectEqual(EndCause.limit, f.actor.get(p).cause);
    try testing.expectEqual(State.running, f.state(c1));
    try testing.expectEqual(State.running, f.state(c2));
    try testing.expectEqualStrings("ymir/yw_c1", f.actor.get(c1).wt_branch);
    try testing.expectEqualStrings("ymir/yw_c2", f.actor.get(c2).wt_branch);
    try testing.expect(!f.has(.{ .kill = c1 }));
    try testing.expect(!f.has(.{ .kill = c2 }));
    try testing.expectEqualStrings("sup:s1", f.actor.report_to(c1));
}

test "subagents actor: an HTTP 400 signature error leaves the run resumable" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const w = try f.admit("yw_sig", "sup:s1", .{});
    const child = try f.admit("yw_child", "yw_sig", .{});
    try f.actor.get(w).set(testing.allocator, "wt_path", "/w/yw_sig");
    try f.actor.get(w).set(testing.allocator, "wt_branch", "ymir/yw_sig");

    const sig_err = "HTTP 400: invalid_request_error: messages.3.content.0: " ++
        "Invalid signature in thinking block";
    const cause = run_module.cause_of_failure(.{
        .class = .permanent,
        .status = 400,
        .message = sig_err,
    });
    try testing.expectEqual(EndCause.provider, cause);
    try f.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = cause,
        .@"error" = sig_err,
    } } } });
    try testing.expectEqual(State.failed, f.state(w));
    try testing.expectEqual(EndCause.provider, f.actor.get(w).cause);
    try testing.expectEqualStrings(sig_err, f.actor.get(w).@"error");
    try testing.expectEqual(State.running, f.state(child));

    // Resume continues the run, clears pending cleanup and error, and keeps its branch.
    try f.send(.{ .@"resume" = .{ .run = w, .text = "" } });
    try testing.expect(f.has(.{ .spawn = w }));
    try testing.expectEqual(State.running, f.state(w));
    try testing.expectEqualStrings("", f.actor.get(w).@"error");
    try testing.expectEqual(Cleanup.none, f.actor.get(w).cleanup);
    try testing.expectEqualStrings("", f.actor.get(w).cleanup_why);
    try testing.expectEqualStrings("ymir/yw_sig", f.actor.get(w).wt_branch);
    try testing.expect(std.mem.find(u8, f.actor.get(w).note, "Invalid signature") != null);

    // 429 overload and curl network error also leave the run resumable.
    const curl_err = "curl: (56) Recv failure: Connection reset by peer";
    try f.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = run_module.cause_of_failure(.{ .class = .transient, .message = curl_err }),
        .@"error" = curl_err,
    } } } });
    try testing.expectEqual(State.failed, f.state(w));
    try f.send(.{ .@"resume" = .{ .run = w, .text = "continue after curl" } });
    try testing.expect(f.has(.{ .spawn = w }));
    try testing.expectEqual(State.running, f.state(w));
    try testing.expectEqual(Cleanup.none, f.actor.get(w).cleanup);

    const rate_err = "HTTP 429: rate limit exceeded";
    try f.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = run_module.cause_of_failure(.{
            .class = .transient,
            .status = 429,
            .message = rate_err,
        }),
        .@"error" = rate_err,
    } } } });
    try testing.expectEqual(State.failed, f.state(w));
    try f.send(.{ .@"resume" = .{ .run = w, .text = "continue after 429" } });
    try testing.expect(f.has(.{ .spawn = w }));
    try testing.expectEqual(State.running, f.state(w));
    try testing.expectEqual(Cleanup.none, f.actor.get(w).cleanup);
}

test "subagents actor: an explicit cancel still cascades to children" {
    var f = Fixture.init(.{ .slots_max = 16, .session_slots_max = 16 });
    defer f.deinit();
    const p = try f.admit("yw_p", "sup:s1", .{});
    const c1 = try f.admit("yw_c1", "yw_p", .{});
    const c2 = try f.admit("yw_c2", "yw_p", .{});
    const g = try f.admit("yw_g", "yw_c1", .{});

    try f.send(.{ .cancel = .{ .run = p, .reason = "cancelled by user" } });
    try testing.expect(f.has(.{ .kill = p }));
    try testing.expect(f.has(.{ .kill = c1 }));
    try testing.expect(f.has(.{ .kill = c2 }));
    try testing.expect(f.has(.{ .kill = g }));
    try testing.expectEqual(State.cancelled, f.state(p));
    try testing.expectEqual(EndCause.cancelled, f.actor.get(p).cause);
    try testing.expectEqual(State.cancelled, f.state(c1));
    try testing.expectEqual(EndCause.cancelled, f.actor.get(c1).cause);
    try testing.expectEqual(State.cancelled, f.state(c2));
    try testing.expectEqual(EndCause.cancelled, f.actor.get(c2).cause);
    try testing.expectEqual(State.cancelled, f.state(g));
    try testing.expectEqual(EndCause.cancelled, f.actor.get(g).cause);
}

test "subagents actor: orchestrator continues once at step limit; a second in a row fails" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    // A regular subagent with no progress fails at once on step_limit with no automatic resume.
    const w = try f.admit("yw_w", "sup:s1", .{});
    f.actor.get(w).role = .subagent;
    try f.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .step_limit,
        .@"error" = "the turn reached its step limit",
    } } } });
    try testing.expectEqual(State.failed, f.state(w));
    try testing.expectEqual(EndCause.step_limit, f.actor.get(w).cause);
    try testing.expect(f.has(.{ .end_notice = w }));
    try testing.expectEqual(@as(u32, 0), f.actor.get(w).restarts);

    // An orchestrator (orchestrator on this base) stays live and resumes automatically once.
    const o = try f.admit("yw_orch", "sup:s1", .{});
    f.actor.get(o).role = .orchestrator;
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .failed = .{
        .cause = .step_limit,
        .@"error" = "the turn reached its step limit",
    } } } });
    try testing.expectEqual(State.running, f.state(o));
    try testing.expect(f.has(.{ .spawn = o }));
    try testing.expect(!f.has(.{ .end_notice = o }));
    try testing.expectEqual(@as(u32, 1), f.actor.get(o).restarts);
    const slot = @backingInt(EndCause.step_limit);
    try testing.expectEqual(@as(u8, 1), f.actor.get(o).retries.counts[slot]);
    try testing.expectEqualStrings(STEP_LIMIT_RESUME_TEXT, f.actor.get(o).resume_text);
    try testing.expect(!f.actor.get(o).resume_task);
    try testing.expect(std.mem.find(u8, f.actor.get(o).note, "step_limit") != null);

    // Progress (e.g. a wait turn) resets the consecutive step-limit counter.
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .wait = .{ .kind = .message } } } });
    try testing.expectEqual(State.sleeping, f.state(o));
    try testing.expectEqual(@as(u8, 0), f.actor.get(o).retries.counts[slot]);
    try f.send(.{ .mail = .{ .run = o, .sender = "yw_child" } });
    try testing.expectEqual(State.running, f.state(o));

    // A step limit after progress auto-continues again once...
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .failed = .{
        .cause = .step_limit,
        .@"error" = "the turn reached its step limit",
    } } } });
    try testing.expectEqual(State.running, f.state(o));
    try testing.expect(!f.has(.{ .end_notice = o }));
    try testing.expectEqual(@as(u8, 1), f.actor.get(o).retries.counts[slot]);

    // ...but a second step limit in a row with no progress fails as step_limit.
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .failed = .{
        .cause = .step_limit,
        .@"error" = "the turn reached its step limit",
    } } } });
    try testing.expectEqual(State.failed, f.state(o));
    try testing.expectEqual(EndCause.step_limit, f.actor.get(o).cause);
    try testing.expect(f.has(.{ .end_notice = o }));
}

test "subagents actor: a subagent with progress continues once at step limit; none fails" {
    var f = Fixture.init(.{ .nudge_report = false });
    defer f.deinit();
    const w = try f.admit("yw_w", "sup:s1", .{});
    f.actor.get(w).role = .subagent;
    // Commits or file changes in the turn: the run resumes with the handoff note.
    try f.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .step_limit,
        .@"error" = "the turn reached its step limit",
        .progress = true,
    } } } });
    try testing.expectEqual(State.running, f.state(w));
    try testing.expect(f.has(.{ .spawn = w }));
    try testing.expect(!f.has(.{ .end_notice = w }));
    try testing.expectEqual(@as(u32, 1), f.actor.get(w).restarts);
    const slot = @backingInt(EndCause.step_limit);
    try testing.expectEqual(@as(u8, 1), f.actor.get(w).retries.counts[slot]);
    try testing.expectEqualStrings(STEP_LIMIT_RESUME_TEXT, f.actor.get(w).resume_text);
    try testing.expect(!f.actor.get(w).resume_task);
    try testing.expect(std.mem.find(u8, f.actor.get(w).note, "step_limit") != null);

    // A second step limit with no progress fails as step_limit.
    try f.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .step_limit,
        .@"error" = "the turn reached its step limit",
    } } } });
    try testing.expectEqual(State.failed, f.state(w));
    try testing.expectEqual(EndCause.step_limit, f.actor.get(w).cause);
    try testing.expect(f.has(.{ .end_notice = w }));
    try testing.expectEqual(@as(u32, 1), f.actor.get(w).restarts);
}

test "subagents actor: parent ending turn without report while children live auto-sleeps" {
    var f = Fixture.init(.{ .nudge_report = true });
    defer f.deinit();

    // (a) Orchestrator ending a plain-text turn without report while 2 children are live
    // enters .sleeping with no end_notice and no nudge.
    const o = try f.admit("yw_o", "sup:s1", .{});
    f.actor.get(o).role = .orchestrator;
    const c1 = try f.admit("yw_c1", "yw_o", .{});
    const c2 = try f.admit("yw_c2", "yw_o", .{});
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .done = "dispatched subagents" } } });
    try testing.expectEqual(State.sleeping, f.state(o));
    try testing.expectEqual(WaitKind.children, f.actor.get(o).wait_kind);
    try testing.expect(!f.has(.{ .end_notice = o }));
    try testing.expect(!f.has(.{ .nudge_notice = o }));
    try testing.expect(!f.actor.get(o).nudged);

    // (b) When 1 of 2 live children completes, the sleeping parent wakes immediately.
    f.actor.get(c1).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = c1, .end = .{ .done = "c1 done" } } });
    try f.send(.{ .told = .{ .run = c1 } });
    try testing.expectEqual(State.running, f.state(o));
    try testing.expect(std.mem.find(u8, f.actor.get(o).resume_text, "yw_c1 ended") != null);

    // (c) Incoming mail wakes the auto-sleeping parent while c2 is still live.
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .done = "waiting on c2" } } });
    try testing.expectEqual(State.sleeping, f.state(o));
    try f.send(.{ .mail = .{ .run = o, .sender = "main" } });
    try testing.expectEqual(State.running, f.state(o));
    try testing.expect(std.mem.find(u8, f.actor.get(o).resume_text, "a message came") != null);

    // (d) When c2 finishes, parent wakes; with 0 live children and report, it ends .done.
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .done = "still waiting on c2" } } });
    try testing.expectEqual(State.sleeping, f.state(o));
    f.actor.get(c2).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = c2, .end = .{ .done = "c2 done" } } });
    try f.send(.{ .told = .{ .run = c2 } });
    try testing.expectEqual(State.running, f.state(o));
    f.actor.get(o).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .done = "all done" } } });
    try testing.expectEqual(State.done, f.state(o));
    try testing.expect(f.has(.{ .end_notice = o }));

    // (d2) Explicit done{} (report != .none) finishes .done even if a child is still live.
    const p_done = try f.admit("yw_pd", "sup:s1", .{});
    f.actor.get(p_done).role = .orchestrator;
    _ = try f.admit("yw_pdc", "yw_pd", .{});
    f.actor.get(p_done).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = p_done, .end = .{ .done = "explicit done" } } });
    try testing.expectEqual(State.done, f.state(p_done));
    try testing.expect(f.has(.{ .end_notice = p_done }));

    // (e) A Lua workflow script emits `.done` only after returning (its waits use `.wait`),
    // so it finishes `.done` even with live children; a subagent/subagent parent auto-sleeps.
    const wf = try f.admit("yw_wf", "sup:s1", .{});
    f.actor.get(wf).role = .workflow;
    _ = try f.admit("yw_wfc", "yw_wf", .{});
    try f.send(.{ .turn_ended = .{ .run = wf, .end = .{ .done = "yw_wfc" } } });
    try testing.expectEqual(State.done, f.state(wf));
    try testing.expect(f.has(.{ .end_notice = wf }));

    const sub = try f.admit("yw_sub", "sup:s1", .{});
    f.actor.get(sub).role = .subagent;
    const subc = try f.admit("yw_subc", "yw_sub", .{});
    try f.send(.{ .turn_ended = .{ .run = sub, .end = .{ .done = "delegated" } } });
    try testing.expectEqual(State.sleeping, f.state(sub));
    try testing.expect(!f.has(.{ .end_notice = sub }));
    try testing.expect(!f.has(.{ .nudge_notice = sub }));
    f.actor.get(subc).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = subc, .end = .{ .done = "subc done" } } });
    try f.send(.{ .told = .{ .run = subc } });
    try testing.expectEqual(State.running, f.state(sub));
}

test "subagents actor: C11 turn without done{} nudges once with deliver_hint then fails no_report" {
    var f = Fixture.init(.{ .enforce_done = true });
    defer f.deinit();

    const roles = [_]struct { id: []const u8, role: run_module.Role, kind: run_module.TaskKind }{
        .{ .id = "yw_w", .role = .subagent, .kind = .fix },
        .{ .id = "yw_r", .role = .reviewer, .kind = .review },
        .{ .id = "yw_s", .role = .specialist, .kind = .design },
        .{ .id = "yw_o", .role = .orchestrator, .kind = .code },
    };
    for (roles) |case| {
        const idx = try f.admit(case.id, "sup:s1", .{});
        f.actor.get(idx).role = case.role;
        f.actor.get(idx).kind = case.kind;

        // First turn without done{} and 0 live children: nudge once with deliver_hint(kind).
        try f.send(.{ .turn_ended = .{ .run = idx, .end = .{ .done = "finished work" } } });
        try testing.expectEqual(State.running, f.state(idx));
        try testing.expect(f.actor.get(idx).no_done_nudged);
        try testing.expect(f.has(.{ .spawn = idx }));
        try testing.expect(f.has(.{ .nudge_notice = idx }));
        try testing.expect(!f.has(.{ .end_notice = idx }));
        try testing.expect(
            std.mem.find(u8, f.actor.get(idx).resume_text, "end with done{") != null,
        );
        try testing.expect(std.mem.find(
            u8,
            f.actor.get(idx).resume_text,
            result_module.done_hint(case.kind),
        ) != null);

        // Second turn without done{}: fails cleanly with EndCause.no_report.
        try f.send(.{ .turn_ended = .{ .run = idx, .end = .{ .done = "still no done" } } });
        try testing.expectEqual(State.failed, f.state(idx));
        try testing.expectEqual(EndCause.no_report, f.actor.get(idx).cause);
        try testing.expect(f.actor.get(idx).@"error".len > 0);
        try testing.expect(f.has(.{ .end_notice = idx }));
        try testing.expect(!f.has(.{ .nudge_notice = idx }));
    }
}

test "subagents actor: C11 done{}, live children auto-sleep, workflow and consultant exempt" {
    var f = Fixture.init(.{ .enforce_done = true });
    defer f.deinit();

    // (a) Turn ending WITH done{} (report != .none) completes normally without nudge.
    const ok_w = try f.admit("yw_ok", "sup:s1", .{});
    f.actor.get(ok_w).role = .subagent;
    f.actor.get(ok_w).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = ok_w, .end = .{ .done = "done" } } });
    try testing.expectEqual(State.done, f.state(ok_w));
    try testing.expectEqual(EndCause.done, f.actor.get(ok_w).cause);
    try testing.expect(!f.actor.get(ok_w).no_done_nudged);
    try testing.expect(!f.has(.{ .nudge_notice = ok_w }));
    try testing.expect(f.has(.{ .end_notice = ok_w }));

    // (b) Parent ending without done{} while live_children > 0 enters .sleeping (Lesson 290).
    const parent_run = try f.admit("yw_par", "sup:s1", .{});
    f.actor.get(parent_run).role = .orchestrator;
    _ = try f.admit("yw_ch", "yw_par", .{});
    try f.send(.{ .turn_ended = .{ .run = parent_run, .end = .{ .done = "waiting" } } });
    try testing.expectEqual(State.sleeping, f.state(parent_run));
    try testing.expectEqual(WaitKind.children, f.actor.get(parent_run).wait_kind);
    try testing.expect(!f.actor.get(parent_run).no_done_nudged);
    try testing.expect(!f.has(.{ .nudge_notice = parent_run }));
    try testing.expect(!f.has(.{ .end_notice = parent_run }));

    // (c) .workflow and .consultant are not nudged or failed with no_report.
    const wf = try f.admit("yw_wf2", "sup:s1", .{});
    f.actor.get(wf).role = .workflow;
    try f.send(.{ .turn_ended = .{ .run = wf, .end = .{ .done = "wf returned" } } });
    try testing.expectEqual(State.done, f.state(wf));
    try testing.expectEqual(EndCause.done, f.actor.get(wf).cause);
    try testing.expect(!f.actor.get(wf).no_done_nudged);
    try testing.expect(!f.has(.{ .nudge_notice = wf }));

    const cons = try f.admit("yw_con", "sup:s1", .{});
    f.actor.get(cons).role = .consultant;
    try f.send(.{ .turn_ended = .{ .run = cons, .end = .{ .done = "my answer" } } });
    try testing.expectEqual(State.done, f.state(cons));
    try testing.expectEqual(EndCause.done, f.actor.get(cons).cause);
    try testing.expect(!f.actor.get(cons).no_done_nudged);
    try testing.expect(!f.has(.{ .nudge_notice = cons }));
}

test "subagents actor: H22 ending a held run clears hold state atomically and told keeps it clear" {
    var f = Fixture.init(.{ .slots_max = 1, .session_slots_max = 1 });
    defer f.deinit();

    // 1. Slot-held queued run cancelled: hold state clears atomically with persist + end_notice.
    _ = try f.admit("yw_busy", "sup:s1", .{});
    const slot_held = try f.admit("yw_slot_held", "sup:s1", .{});
    try testing.expectEqual(State.queued, f.state(slot_held));
    try testing.expectEqual(run_module.Held.global, f.actor.get(slot_held).held);
    try testing.expectEqual(@as(u32, 1), f.actor.get(slot_held).held_max);

    try f.send(.{ .cancel = .{ .run = slot_held, .reason = "cancelled while held" } });
    try testing.expectEqual(State.cancelled, f.state(slot_held));
    try testing.expectEqual(run_module.Held.none, f.actor.get(slot_held).held);
    try testing.expectEqual(@as(u32, 0), f.actor.get(slot_held).held_max);
    try testing.expectEqual(WaitKind.none, f.actor.get(slot_held).wait_kind);
    try testing.expectEqual(@as(i64, 0), f.actor.get(slot_held).wait_until);
    try testing.expect(f.has(.{ .persist = slot_held }));
    try testing.expect(f.has(.{ .end_notice = slot_held }));
    try testing.expect(f.actor.entries.items[slot_held].end_notice_pending);

    try f.send(.{ .told = .{ .run = slot_held } });
    try testing.expect(f.actor.get(slot_held).told);
    try testing.expectEqual(run_module.Held.none, f.actor.get(slot_held).held);
    try testing.expectEqual(@as(u32, 0), f.actor.get(slot_held).held_max);
    try testing.expect(!f.actor.entries.items[slot_held].end_notice_pending);
    try testing.expect(f.has(.{ .persist = slot_held }));

    // 2. Limit-held queued run stopped: wait_kind/wait_until/held clear atomically.
    // 2. Limit-held queued run stopped: wait_kind/wait_until/held clear atomically.
    var limited: Run = .{
        .wait_kind = .limit,
        .held = .session,
        .held_max = 1,
    };
    errdefer limited.deinit(testing.allocator);
    try limited.set(testing.allocator, "id", "yw_limit_held");
    try limited.set(testing.allocator, "parent", "sup:s1");
    try f.send(.{ .admit = limited });
    const lim = f.actor.find("yw_limit_held").?;
    try testing.expectEqual(WaitKind.limit, f.actor.get(lim).wait_kind);
    try testing.expect(f.actor.get(lim).wait_until > 0);

    try f.send(.{ .limit = .{ .run = lim, .act = .stop, .reason = "budget" } });
    try testing.expectEqual(State.cancelled, f.state(lim));
    try testing.expectEqual(run_module.Held.none, f.actor.get(lim).held);
    try testing.expectEqual(@as(u32, 0), f.actor.get(lim).held_max);
    try testing.expectEqual(WaitKind.none, f.actor.get(lim).wait_kind);
    try testing.expectEqual(@as(i64, 0), f.actor.get(lim).wait_until);
    try testing.expect(f.has(.{ .end_notice = lim }));
}

test "subagents actor: H22 tick retries stranded end_notice until told arrives" {
    var f = Fixture.init(.{});
    defer f.deinit();

    const parent = try f.admit("yw_p", "sup:s1", .{});
    const child = try f.admit("yw_c", "yw_p", .{});
    try f.send(.{ .turn_ended = .{
        .run = parent,
        .end = .{ .wait = .{ .kind = .subagent, .arg = "yw_c" } },
    } });
    try testing.expectEqual(State.sleeping, f.state(parent));

    // Child completes, emitting end_notice, but delivery/told fails so `.told` never arrives.
    f.actor.get(child).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "done" } } });
    try testing.expect(f.has(.{ .end_notice = child }));
    try testing.expect(!f.actor.get(child).told);
    try testing.expect(f.actor.entries.items[child].end_notice_pending);
    try testing.expectEqual(State.sleeping, f.state(parent));
    // Next tick retries end_notice instead of stranding it until restart.
    f.now_ms += 1_000;
    try f.send(.tick);
    try testing.expect(f.has(.{ .end_notice = child }));
    try testing.expect(f.actor.entries.items[child].end_notice_pending);

    // Once told succeeds, parent wakes and later ticks emit no duplicate end_notice.
    try f.send(.{ .told = .{ .run = child } });
    try testing.expect(f.actor.get(child).told);
    try testing.expect(!f.actor.entries.items[child].end_notice_pending);
    try testing.expectEqual(State.running, f.state(parent));

    f.now_ms += 1_000;
    try f.send(.tick);
    try testing.expect(!f.has(.{ .end_notice = child }));
}

test "subagents actor: deduplicates repeated wakes and assignments while preserving distinct ones" {
    var f = Fixture.init(.{
        .slots_max = 4,
        .session_slots_max = 4,
        .orchestrator_slots_max = 1,
        .nudge_report = false,
    });
    defer f.deinit();

    // Hold the sole orchestrator slot with `busy` so `o` stays `.queued` while waking.
    const busy = try f.admit("yw_busy_o", "sup:s1", .{});
    f.actor.get(busy).role = .orchestrator;
    const o = try f.admit("yw_o", "sup:s1", .{});
    f.actor.get(o).role = .orchestrator;
    const c1 = try f.admit("yw_c1", "yw_o", .{});
    const c2 = try f.admit("yw_c2", "yw_o", .{});

    // Free the slot temporarily to let `o` spawn and then sleep waiting on its children.
    try f.send(.{ .pause = .{ .run = busy } });
    try testing.expectEqual(State.running, f.state(o));
    try f.send(.{ .turn_ended = .{ .run = o, .end = .{ .done = "delegated" } } });
    try testing.expectEqual(State.sleeping, f.state(o));
    try f.send(.{ .@"resume" = .{ .run = busy, .text = "hold slot" } });
    try testing.expectEqual(State.running, f.state(busy));

    // c1 finishes -> wakes `o` into `.queued` (orchestrator slot is held by `busy`).
    f.actor.get(c1).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = c1, .end = .{ .done = "c1 done" } } });
    try f.send(.{ .told = .{ .run = c1 } });
    try testing.expectEqual(State.queued, f.state(o));
    try testing.expectEqualStrings("[ymir wake] yw_c1 ended", f.actor.get(o).resume_text);

    // Duplicate wake for c1 while `o` is already `.queued` is a no-op (no duplicate text).
    var dup_out: Effects = .{};
    try f.actor.wake(o, .{ .subagent_ended = "yw_c1" }, &dup_out);
    try testing.expectEqual(@as(u32, 0), dup_out.len);
    try testing.expectEqualStrings("[ymir wake] yw_c1 ended", f.actor.get(o).resume_text);

    // Distinct mail wake while `.queued` is preserved, and a second identical mail is deduplicated.
    try f.send(.{ .mail = .{ .run = o, .sender = "main" } });
    try testing.expect(f.has(.{ .persist = o }));
    try testing.expectEqualStrings(
        "[ymir wake] yw_c1 ended\n[ymir wake] a message came",
        f.actor.get(o).resume_text,
    );
    try f.send(.{ .mail = .{ .run = o, .sender = "main" } });
    try testing.expect(!f.has(.{ .persist = o }));
    try testing.expectEqualStrings(
        "[ymir wake] yw_c1 ended\n[ymir wake] a message came",
        f.actor.get(o).resume_text,
    );

    // Distinct board assignment via `.resume` is kept; duplicate identical assignment is ignored.
    try f.send(.{ .@"resume" = .{ .run = o, .text = "assign step 4" } });
    try testing.expect(f.has(.{ .persist = o }));
    try testing.expect(f.actor.get(o).resume_task);
    try testing.expectEqualStrings(
        "[ymir wake] yw_c1 ended\n[ymir wake] a message came\nassign step 4",
        f.actor.get(o).resume_text,
    );
    try f.send(.{ .@"resume" = .{ .run = o, .text = "assign step 4" } });
    try testing.expect(!f.has(.{ .persist = o }));
    try testing.expectEqualStrings(
        "[ymir wake] yw_c1 ended\n[ymir wake] a message came\nassign step 4",
        f.actor.get(o).resume_text,
    );

    // c2 finishes while `o` is still `.queued` -> distinct `.children_ended` wake is preserved.
    f.actor.get(c2).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = c2, .end = .{ .done = "c2 done" } } });
    try f.send(.{ .told = .{ .run = c2 } });
    try testing.expectEqualStrings(
        "[ymir wake] yw_c1 ended\n[ymir wake] a message came\nassign step 4\n" ++
            "[ymir wake] all your subagents ended",
        f.actor.get(o).resume_text,
    );

    // Once `o` spawns and is `.running`, duplicate `wake()` or `.typed_wake` is a safe no-op.
    try f.send(.{ .pause = .{ .run = busy } });
    try testing.expectEqual(State.running, f.state(o));
    var running_out: Effects = .{};
    try f.actor.wake(o, .children_ended, &running_out);
    try testing.expectEqual(@as(u32, 0), running_out.len);
    try testing.expectEqual(State.running, f.state(o));
    try f.send(.{ .typed_wake = .{
        .run = o,
        .text = "[ymir wake] typed",
        .arg = "{}",
        .keep_wait = false,
    } });
    try testing.expectEqual(State.running, f.state(o));

    // Typed wake while `.sleeping` -> `.queued` deduplicates identical wakes and keeps new ones.
    try f.send(.{ .turn_ended = .{
        .run = o,
        .end = .{ .wait = .{ .kind = .typed, .arg = "{\"k\":1}", .until_ms = f.now_ms + 60_000 } },
    } });
    try f.send(.{ .@"resume" = .{ .run = busy, .text = "hold slot again" } });
    try f.send(.{ .typed_wake = .{
        .run = o,
        .text = "[ymir wake] mail #1",
        .arg = "{\"handled_id\":1}",
        .keep_wait = true,
    } });
    try testing.expectEqual(State.queued, f.state(o));
    try f.send(.{ .typed_wake = .{
        .run = o,
        .text = "[ymir wake] mail #1",
        .arg = "{\"handled_id\":1}",
        .keep_wait = true,
    } });
    try testing.expect(!f.has(.{ .persist = o }));
    try f.send(.{ .typed_wake = .{
        .run = o,
        .text = "[ymir wake] mail #2",
        .arg = "{\"handled_id\":2}",
        .keep_wait = false,
    } });
    try testing.expect(f.has(.{ .persist = o }));
    try testing.expectEqualStrings(
        "[ymir wake] mail #1\n[ymir wake] mail #2",
        f.actor.get(o).resume_text,
    );
    try testing.expectEqual(@as(i64, 0), f.actor.get(o).wait_until);
}

test "subagents actor: parked sleeping run clears stale flags and reactivates cleanly" {
    var f = Fixture.init(.{ .nudge_report = false, .idle_alarm_min = 10 });
    defer f.deinit();

    const p = try f.admit("yw_parked", "sup:s1", .{});
    f.actor.entries.items[p].child_history = .some;
    const started = f.actor.get(p).started_ms;
    f.now_ms = started + 1_000;
    try f.send(.{ .activity = .{ .run = p, .tool = false, .activity = .writing } });
    // Trigger stall before parking.
    f.now_ms = started + STALL_MS + 2_000;
    try f.send(.tick);
    try testing.expect(f.actor.get(p).stalled);

    // Park the run waiting for a message: stale stall/activity flags clear immediately.
    try f.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .message, .arg = "main", .until_ms = 0 } },
    } });
    try testing.expectEqual(State.sleeping, f.state(p));
    try testing.expect(!f.actor.get(p).stalled);
    try testing.expectEqual(run_module.Activity.unknown, f.actor.get(p).activity);
    try testing.expectEqual(@as(i64, 0), f.actor.get(p).tool_since_ms);

    // Long sleep produces no stall_notice and no idle_notice.
    f.now_ms += 3 * STALL_MS;
    try f.send(.tick);
    try testing.expectEqual(State.sleeping, f.state(p));
    try testing.expect(!f.actor.get(p).stalled);
    try testing.expect(!f.has(.{ .stall_notice = p }));
    for (f.out.slice()) |eff| {
        try testing.expect(eff != .idle_notice);
    }

    // Mail reactivates cleanly to `.running` with stale `wait_arg` cleared.
    try f.send(.{ .mail = .{ .run = p, .sender = "main" } });
    try testing.expectEqual(State.running, f.state(p));
    try testing.expectEqual(WaitKind.none, f.actor.get(p).wait_kind);
    try testing.expectEqualStrings("", f.actor.get(p).wait_arg);
    try testing.expect(!f.actor.get(p).stalled);
    try testing.expect(f.has(.{ .spawn = p }));
}

test "subagents actor: progress-aware watchdog spares active progress and live children" {
    var f = Fixture.init(.{ .nudge_report = false, .idle_alarm_min = 10 });
    defer f.deinit();

    // (a) Orchestrator delegating multi-wave children stays `.running` without false stall while
    // children are live, and gets a full STALL_MS window after the last child completes.
    const o = try f.admit("yw_orch", "sup:s1", .{});
    f.actor.get(o).role = .orchestrator;
    f.now_ms = f.actor.get(o).started_ms + 1_000;
    try f.send(.{ .activity = .{ .run = o, .tool = false } });

    const c1 = try f.admit("yw_wave1", "yw_orch", .{});
    f.now_ms += 1_000;
    try f.send(.{ .activity = .{ .run = c1, .tool = true, .name = "bash", .call = "zig build" } });

    // Advance well past STALL_MS while child is live: orchestrator must not be killed or stalled.
    f.now_ms += 2 * STALL_MS;
    try f.send(.tick);
    try testing.expectEqual(State.running, f.state(o));
    try testing.expect(!f.actor.get(o).stalled);
    try testing.expect(!f.has(.{ .stall_notice = o }));
    try testing.expect(!f.has(.{ .kill = o }));

    // Child finishes: parent's heard_ms refreshes, so immediate tick does NOT stall parent.
    const ended_at = f.now_ms;
    f.actor.get(c1).report = .pass;
    try f.send(.{ .turn_ended = .{ .run = c1, .end = .{ .done = "wave1 ok" } } });
    try f.send(.{ .told = .{ .run = c1 } });
    f.now_ms = ended_at + 1_000;
    try f.send(.tick);
    try testing.expectEqual(State.running, f.state(o));
    try testing.expect(!f.actor.get(o).stalled);

    // If orchestrator then goes silent for > STALL_MS with 0 live children and no tool, it stalls.
    f.now_ms = ended_at + STALL_MS + 1;
    try f.send(.tick);
    try testing.expect(f.actor.get(o).stalled);
    try testing.expect(f.has(.{ .stall_notice = o }));

    // (b) Subagent in a long tool call with real CPU progress gets neither stall nor idle alarm.
    const w = try long_run(&f, "yw_build");
    f.actor.entries.items[w].child_history = .some;
    const until = f.now_ms + 3 * STALL_MS;
    try testing.expectEqual(@as(u32, 0), try long_checks_until(&f, w, until, 5));
    try f.send(.tick);
    try testing.expectEqual(State.running, f.state(w));
    try testing.expect(!f.actor.get(w).stalled);
    for (f.out.slice()) |eff| {
        if (eff == .idle_notice) try testing.expect(eff.idle_notice.run != w);
    }
}
