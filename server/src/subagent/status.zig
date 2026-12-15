//! How a subagent is, for its parent, the user and the app: a phase (the top state) and a
//! reason in that phase. The host computes it from the run row and the facts only it has
//! (a planned retry, a call to the parent, the start's git work). Pure: no store, no clock.

const Status = @This();

const std = @import("std");
const run_module = @import("run.zig");
const Run = run_module.Run;
const ParentAction = @import("../prompts/coordination.zig").ParentAction;

phase: Phase,
reason: Reason,

pub const Phase = enum { queued, running, idle, blocked, done, failed };

pub const Reason = enum {
    // queued: no process yet
    /// Its first start.
    new,
    /// A subagents-at-once limit holds it.
    slot,
    /// Its start's git work runs.
    preparing,
    /// Resumed or woken: it starts again.
    @"resume",
    /// It ended for a transient cause; the host resumes it after a backoff.
    retry_wait,
    /// Its turn ended without report{}; it was asked once to call it.
    report_nudge,
    // running: a process works on its turn
    working,
    /// It waits for a claim another run holds.
    waiting_lock,
    /// The provider failed a request; its runner retries.
    retrying_provider,
    /// Nothing heard while no tool runs.
    stalled,
    /// One tool call runs past `Actor.LONG_RUNNING_MS`; the host checks its progress.
    long_running,
    /// Its agent reports a focus signal (`Run.drift`): rounds without progress, reads off its
    /// task, rereads or uses outside the project.
    drifting,
    // idle: no process; it waits for something
    waiting_message,
    waiting_reply,
    waiting_subagent,
    waiting_children,
    waiting_timer,
    /// The app quit with "stop and save": only a resume wakes it.
    paused,
    /// Its turn ended without report{} after the one nudge: its parent decides.
    no_report,
    // blocked: someone must act
    /// Its cleanup waits for a person.
    needs_user,
    /// It waits for the answer to its call to its parent.
    needs_answer,
    reported_blocked,
    // done
    pass,
    issues,
    /// Ended well; no report{} was expected.
    answered,
    // failed
    /// The provider refused or failed the request (login, connection, overload, provider, quota).
    provider,
    context_limit,
    start,
    tool,
    crash,
    cancelled,
    host_restart,
    /// A limit plugin stopped it; `error` holds the reason.
    limit,
    /// The turn reached its step limit.
    step_limit,
    other,

    const LEGACY = std.StaticStringMap(Reason).initComptime(.{
        .{ "waiting_worker", .waiting_subagent },
    });

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: *std.json.Scanner,
        options: std.json.ParseOptions,
    ) std.json.ParseError(std.json.Scanner)!Reason {
        const word = try std.json.innerParse([]const u8, arena, source, options);
        return std.meta.stringToEnum(Reason, word) orelse LEGACY.get(word) orelse
            error.InvalidEnumTag;
    }
};

/// What the run row does not say; only the host knows them all.
pub const Facts = struct {
    /// The host resumes it by itself.
    retrying: bool = false,
    /// Admitted; its git work runs.
    preparing: bool = false,
    /// Sleeping on the reply to a call it sent its parent.
    asks_parent: bool = false,
};

/// A run that should end with report{}: a plan step's subagent, or a task that asks for it.
/// A consultant answers its caller instead.
pub fn report_expected(run: *const Run) bool {
    if (run.role == .consultant or run.role == .workflow) return false;
    return (run.plan > 0 and run.step > 0) or std.mem.find(u8, run.task, "report{") != null;
}

pub fn status_of(run: *const Run, facts: Facts) Status {
    return switch (run.state) {
        .queued => if (facts.preparing)
            .{ .phase = .queued, .reason = .preparing }
        else if (run.nudged)
            .{ .phase = .queued, .reason = .report_nudge }
        else if (run.held != .none)
            .{ .phase = .queued, .reason = .slot }
        else if (run.attempts > 0)
            .{ .phase = .queued, .reason = .@"resume" }
        else
            .{ .phase = .queued, .reason = .new },
        .running => .{ .phase = .running, .reason = if (run.stalled)
            .stalled
        else if (run.lock_wait)
            .waiting_lock
        else if (run.long_running)
            .long_running
        else if (run.activity == .retry)
            .retrying_provider
        else if (run.nudged)
            .report_nudge
        else if (run.drift != .none)
            .drifting
        else
            .working },
        .sleeping => switch (run.wait_kind) {
            .paused => .{ .phase = .idle, .reason = .paused },
            .reply => if (facts.asks_parent) .{
                .phase = .blocked,
                .reason = .needs_answer,
            } else .{ .phase = .idle, .reason = .waiting_reply },
            .subagent, .typed => .{ .phase = .idle, .reason = .waiting_subagent },
            .children => .{ .phase = .idle, .reason = .waiting_children },
            .timer => .{ .phase = .idle, .reason = .waiting_timer },
            // A limit hold waits for a resume or the limit's release: no reason of its own.
            .none, .message, .limit => .{ .phase = .idle, .reason = .waiting_message },
        },
        .done => if (run.needs_you())
            .{ .phase = .blocked, .reason = .needs_user }
        else switch (run.report) {
            .pass => .{ .phase = .done, .reason = .pass },
            .issues => .{ .phase = .done, .reason = .issues },
            .blocked => .{ .phase = .blocked, .reason = .reported_blocked },
            .none => if (report_expected(run)) .{
                .phase = .idle,
                .reason = .no_report,
            } else .{ .phase = .done, .reason = .answered },
        },
        .failed, .died, .cancelled => if (run.needs_you())
            .{ .phase = .blocked, .reason = .needs_user }
        else if (facts.retrying)
            .{ .phase = .queued, .reason = .retry_wait }
        else
            .{ .phase = .failed, .reason = failed_reason(run) },
    };
}

/// Whether a saved phase can belong to execution state `state`: a row that another writer
/// changed keeps an old phase.
pub fn fits(state: run_module.State, phase: Phase) bool {
    return switch (state) {
        .queued => phase == .queued,
        .running => phase == .running,
        .sleeping => phase == .idle or phase == .blocked,
        .done => phase == .done or phase == .idle or phase == .blocked,
        .failed, .died, .cancelled => phase == .failed or phase == .queued or phase == .blocked,
    };
}

/// A reader's status of a run and when it began (ms).
pub const Read = struct { status: Status, since: i64 };

/// The status the host saved when it fits the run's state, else the one derived from the
/// row and `facts`. Since: when it began; a row with no time: its end, start or creation.
pub fn read(run: *const Run, facts: Facts) Read {
    const saved: ?Status = if (run.phase) |phase|
        (if (fits(run.state, phase)) .{ .phase = phase, .reason = run.reason } else null)
    else
        null;
    const since = if (run.phase_ms > 0)
        run.phase_ms
    else if (run.ended_ms > 0)
        run.ended_ms
    else if (run.started_ms > 0)
        run.started_ms
    else
        run.created_ms;
    return .{ .status = saved orelse status_of(run, facts), .since = since };
}

/// Writes "phase: reason", then in parentheses what makes it precise: the limit, the cause,
/// the provider retry, the nudge.
pub fn write_text(
    w: *std.Io.Writer,
    run: *const Run,
    status: Status,
) std.Io.Writer.Error!void {
    try w.print("{t}: {t}", .{ status.phase, status.reason });
    switch (status.reason) {
        .slot => try w.print(" ({t} limit {d})", .{ run.held, run.held_max }),
        .paused => try w.print(" ({t})", .{run.pause_cause}),
        .retry_wait, .provider => try w.print(" ({t})", .{run.cause}),
        .retrying_provider => if (run.retry_of > 0)
            try w.print(" (attempt {d} of {d})", .{ run.retry_n, run.retry_of }),
        .no_report => if (run.nudged or run.no_done_nudged) try w.writeAll(" (nudged once)"),
        .drifting => try w.print(" ({t})", .{run.drift}),
        .long_running => {
            try w.print(" ({s}", .{run.tool_name});
            if (run.tool_call.len > 0) try w.print(" {s}", .{run.tool_call});
            try w.writeAll(" · ");
            try write_long_check(w, run);
            try w.writeAll(")");
        },
        else => {},
    }
}

/// The last check of a long running call: "progress", "waits for <reason>", "no progress
/// since HH:MM UTC" or "not checked yet".
pub fn write_long_check(w: *std.Io.Writer, run: *const Run) std.Io.Writer.Error!void {
    switch (run.long_check) {
        .none => try w.writeAll("not checked yet"),
        .progress => try w.writeAll("progress"),
        .waiting => try w.print("waits for {s}", .{run.long_wait.reason()}),
        .no_progress => {
            const seconds = @divFloor(run.long_progress_ms, std.time.ms_per_s);
            // Unsigned, so that the clock time prints with no sign.
            const day_s: u32 = @intCast(@mod(seconds, std.time.s_per_day));
            try w.print("no progress since {d:0>2}:{d:0>2} UTC", .{
                day_s / std.time.s_per_hour,
                day_s % std.time.s_per_hour / std.time.s_per_min,
            });
        },
    }
}

/// What the parent can do now; empty: nothing, the run goes on by itself.
pub fn next(reason: Reason) []const u8 {
    // No caller gives an id: the status line that this text follows names the run.
    const id = ParentAction.ANY_ID;
    const message = comptime ParentAction.text(.message, id);
    const cancel = comptime ParentAction.text(.cancel, id);
    const restart = comptime ParentAction.text(.@"resume", id);
    return switch (reason) {
        .slot => "it starts when a slot frees; " ++ comptime ParentAction.text(.raise_limit, id) ++
            " raises the tree's limit, or cancel it (" ++ cancel ++ ")",
        .retry_wait => "the host resumes it after a backoff; cancel it to stop",
        .report_nudge => "it was asked once to call report{}; its end comes next",
        .waiting_lock => "it waits for a claim another run holds; the holder's end or release " ++
            "frees it",
        .retrying_provider => "its runner retries the provider; steer or cancel it if this lasts",
        .stalled => "steer it (" ++ message ++ ") or cancel it (" ++ cancel ++ ")",
        .long_running => "its tool call runs long; the host checks its progress and tells " ++
            "you when it stops; steer or cancel it if it should not take this long",
        .drifting => "read its activity (" ++ comptime ParentAction.text(.activity, id) ++
            "); steer it back to its task (" ++ message ++ ") or cancel it (" ++ cancel ++ ")",
        // Pinned byte for byte by a test of the runner (runner/coordination.zig): the call
        // is `ParentAction.message`.
        .waiting_message => "a message wakes it (msg send)",
        .paused => "resume it (" ++ restart ++ ")",
        .no_report => "read its answer; resume it with text that asks for report{}, or accept " ++
            "the answer",
        .needs_user => "the user ends its cleanup (cleanup_resolve keep, retry or discard)",
        .needs_answer => "answer its call (" ++ comptime ParentAction.text(.reply, id) ++ ")",
        .reported_blocked => "read its summary; remove what blocks it and resume it, or " ++
            "reassign the work",
        .provider => "fix the provider (login, quota, network), then resume it (" ++ restart ++
            ")",
        .context_limit => "start a fresh subagent from its brief (" ++
            comptime ParentAction.text(.brief, id) ++ ")",
        .step_limit => "resume it to continue (" ++ restart ++ ")",
        .limit => "read the historical error; resume it if the task still applies",
        .crash, .start, .tool, .host_restart, .other => "read its error; resume it once the " ++
            "cause is fixed, or do the task another way",
        .new,
        .preparing,
        .@"resume",
        .working,
        .waiting_reply,
        .waiting_subagent,
        .waiting_children,
        .waiting_timer,
        .pass,
        .issues,
        .answered,
        .cancelled,
        => "",
    };
}

/// Why a run failed, from its end cause, else its state.
pub fn failed_reason(run: *const Run) Reason {
    return switch (run.cause) {
        .login, .connection, .overload, .provider, .quota => .provider,
        .context_limit => .context_limit,
        .start => .start,
        .tool => .tool,
        .crash => .crash,
        .cancelled => .cancelled,
        .host_restart => .host_restart,
        .limit => .limit,
        .step_limit => .step_limit,
        .no_report => .no_report,
        .none, .done, .other => switch (run.state) {
            .cancelled => .cancelled,
            .died => .crash,
            else => .other,
        },
    };
}

const testing = std.testing;

test "subagents status: a reader takes the saved status when it fits the run's state" {
    const saved: Run = .{
        .state = .failed,
        .phase = .queued,
        .reason = .retry_wait,
        .phase_ms = 7,
        .ended_ms = 5,
    };
    const fit = read(&saved, .{});
    try testing.expectEqual(Reason.retry_wait, fit.status.reason);
    try testing.expectEqual(@as(i64, 7), fit.since);
    // A row another writer changed keeps an old phase: the reader derives its own.
    const changed: Run = .{ .state = .running, .phase = .queued, .reason = .preparing };
    try testing.expectEqual(Reason.working, read(&changed, .{}).status.reason);
    const old: Run = .{ .state = .done, .ended_ms = 5, .started_ms = 3 };
    try testing.expectEqual(@as(i64, 5), read(&old, .{}).since);
}

test "subagents status: the status table" {
    const Row = struct { run: Run, facts: Facts = .{}, phase: Phase, reason: Reason };
    const rows = [_]Row{
        .{ .run = .{}, .phase = .queued, .reason = .new },
        .{ .run = .{}, .facts = .{ .preparing = true }, .phase = .queued, .reason = .preparing },
        .{ .run = .{ .nudged = true }, .phase = .queued, .reason = .report_nudge },
        .{ .run = .{ .held = .tree }, .phase = .queued, .reason = .slot },
        .{ .run = .{ .attempts = 1 }, .phase = .queued, .reason = .@"resume" },
        .{ .run = .{ .state = .running }, .phase = .running, .reason = .working },
        .{ .run = .{
            .state = .running,
            .stalled = true,
            .lock_wait = true,
        }, .phase = .running, .reason = .stalled },
        .{
            .run = .{ .state = .running, .lock_wait = true },
            .phase = .running,
            .reason = .waiting_lock,
        },
        .{
            .run = .{ .state = .running, .activity = .retry },
            .phase = .running,
            .reason = .retrying_provider,
        },
        .{
            .run = .{ .state = .running, .nudged = true },
            .phase = .running,
            .reason = .report_nudge,
        },
        .{
            .run = .{ .state = .running, .drift = .reread },
            .phase = .running,
            .reason = .drifting,
        },
        .{
            .run = .{ .state = .running, .nudged = true, .drift = .reread },
            .phase = .running,
            .reason = .report_nudge,
        },
        .{ .run = .{
            .state = .sleeping,
            .wait_kind = .paused,
        }, .phase = .idle, .reason = .paused },
        .{
            .run = .{ .state = .sleeping, .wait_kind = .reply },
            .phase = .idle,
            .reason = .waiting_reply,
        },
        .{ .run = .{
            .state = .sleeping,
            .wait_kind = .reply,
        }, .facts = .{ .asks_parent = true }, .phase = .blocked, .reason = .needs_answer },
        .{ .run = .{
            .state = .sleeping,
            .wait_kind = .subagent,
        }, .phase = .idle, .reason = .waiting_subagent },
        .{ .run = .{
            .state = .sleeping,
            .wait_kind = .children,
        }, .phase = .idle, .reason = .waiting_children },
        .{
            .run = .{ .state = .sleeping, .wait_kind = .timer },
            .phase = .idle,
            .reason = .waiting_timer,
        },
        .{ .run = .{
            .state = .sleeping,
            .wait_kind = .message,
        }, .phase = .idle, .reason = .waiting_message },
        .{ .run = .{ .state = .done, .report = .pass }, .phase = .done, .reason = .pass },
        .{ .run = .{ .state = .done, .report = .issues }, .phase = .done, .reason = .issues },
        .{
            .run = .{ .state = .done, .report = .blocked },
            .phase = .blocked,
            .reason = .reported_blocked,
        },
        .{ .run = .{ .state = .done, .plan = 3, .step = 1 }, .phase = .idle, .reason = .no_report },
        .{ .run = .{
            .state = .done,
            .task = "end with report{status}",
        }, .phase = .idle, .reason = .no_report },
        .{ .run = .{
            .state = .done,
            .role = .consultant,
            .task = "report{",
        }, .phase = .done, .reason = .answered },
        .{ .run = .{ .state = .done }, .phase = .done, .reason = .answered },
        .{ .run = .{
            .state = .done,
            .report = .pass,
            .cleanup = .waiting,
            .cleanup_why = "needs you: the tree holds files",
        }, .phase = .blocked, .reason = .needs_user },
        .{ .run = .{
            .state = .done,
            .report = .pass,
            .cleanup = .waiting,
            .cleanup_why = "cleanup waits for approval: not merged",
        }, .phase = .done, .reason = .pass },
        .{ .run = .{ .state = .failed, .cause = .quota }, .phase = .failed, .reason = .provider },
        .{ .run = .{ .state = .failed, .cause = .login }, .phase = .failed, .reason = .provider },
        .{ .run = .{
            .state = .failed,
            .cause = .context_limit,
        }, .phase = .failed, .reason = .context_limit },
        .{ .run = .{
            .state = .failed,
            .cause = .step_limit,
        }, .phase = .failed, .reason = .step_limit },
        .{ .run = .{ .state = .failed, .cause = .start }, .phase = .failed, .reason = .start },
        .{ .run = .{ .state = .failed, .cause = .tool }, .phase = .failed, .reason = .tool },
        .{ .run = .{ .state = .died, .cause = .crash }, .phase = .failed, .reason = .crash },
        .{ .run = .{ .state = .died }, .phase = .failed, .reason = .crash },
        .{ .run = .{ .state = .cancelled }, .phase = .failed, .reason = .cancelled },
        .{ .run = .{
            .state = .failed,
            .cause = .host_restart,
        }, .phase = .failed, .reason = .host_restart },
        .{ .run = .{ .state = .failed }, .phase = .failed, .reason = .other },
        .{ .run = .{ .state = .cancelled, .cause = .limit }, .phase = .failed, .reason = .limit },
        .{
            .run = .{ .state = .sleeping, .wait_kind = .limit },
            .phase = .idle,
            .reason = .waiting_message,
        },
        .{ .run = .{ .wait_kind = .limit }, .phase = .queued, .reason = .new },
        .{
            .run = .{ .state = .failed, .cause = .connection },
            .facts = .{ .retrying = true },
            .phase = .queued,
            .reason = .retry_wait,
        },
        .{ .run = .{
            .state = .failed,
            .cleanup = .waiting,
            .cleanup_why = "needs you: not merged",
        }, .phase = .blocked, .reason = .needs_user },
    };
    for (rows, 0..) |row, i| {
        const got = status_of(&row.run, row.facts);

        if (got.phase != row.phase or got.reason != row.reason) {
            std.debug.print(
                "row {d}: {t} {t}, want {t} {t}\n",
                .{ i, got.phase, got.reason, row.phase, row.reason },
            );
            return error.TestUnexpectedResult;
        }
    }
}

test "subagents status: the status text names the detail; next says what the parent can do" {
    try expect_text(.{ .held = .tree, .held_max = 3 }, .{}, "queued: slot (tree limit 3)", "it " ++
        "starts when a slot frees; subagent.handoff{limit=N} raises the tree's limit, or " ++
        "cancel it (subagent.cancel{id=\"...\"})");
    const retried: Run = .{ .state = .running, .activity = .retry, .retry_n = 2, .retry_of = 4 };
    const retrying = "its runner retries the provider; steer or cancel it if this lasts";
    try expect_text(retried, .{}, "running: retrying_provider (attempt 2 of 4)", retrying);
    try expect_text(
        .{ .state = .running, .activity = .retry },
        .{},
        "running: retrying_provider",
        retrying,
    );
    try expect_text(.{ .state = .running, .nudged = true }, .{}, "running: report_nudge", "it " ++
        "was asked once to call report{}; its end comes next");
    try expect_text(.{ .state = .running, .drift = .idle }, .{}, "running: drifting (idle)", "" ++
        "read its activity (subagent.status{id=\"...\", activity=true}); steer it back to its " ++
        "task (msg{to=\"...\", text=\"...\"}) or cancel it (subagent.cancel{id=\"...\"})");
    try expect_text(.{ .state = .running, .stalled = true }, .{}, "running: stalled", "steer " ++
        "it (msg{to=\"...\", text=\"...\"}) or cancel it (subagent.cancel{id=\"...\"})");
    try expect_text(
        .{ .state = .sleeping, .wait_kind = .reply },
        .{ .asks_parent = true },
        "blocked: needs_answer",
        "answer its call (msg{reply=N, text=\"...\"})",
    );
    const no_report = "read its answer; resume it with text that asks for report{}, or " ++
        "accept the answer";
    try expect_text(
        .{ .state = .done, .task = "report{", .nudged = true },
        .{},
        "idle: no_report (nudged once)",
        no_report,
    );
    try expect_text(.{ .state = .done, .task = "report{" }, .{}, "idle: no_report", no_report);
    try expect_text(.{ .state = .done, .report = .blocked }, .{}, "blocked: reported_blocked", "" ++
        "read its summary; remove what blocks it and resume it, or reassign the work");
    try expect_text(.{ .state = .done, .report = .pass }, .{}, "done: pass", "");
    try expect_text(.{ .state = .failed, .cause = .quota }, .{}, "failed: provider (quota)", "" ++
        "fix the provider (login, quota, network), then resume it " ++
        "(subagent.handoff{id=\"...\", restart=true, text=\"...\"})");
    try expect_text(
        .{ .state = .failed, .cause = .context_limit },
        .{},
        "failed: context_limit",
        "start a fresh subagent from its brief (subagent.status{id=\"...\", brief=true})",
    );
    try expect_text(.{ .state = .cancelled }, .{}, "failed: cancelled", "");
    try expect_text(.{ .state = .cancelled, .cause = .limit }, .{}, "failed: limit", "read the " ++
        "historical error; resume it if the task still applies");
    try expect_text(.{ .state = .died }, .{}, "failed: crash", "read its error; resume it once " ++
        "the cause is fixed, or do the task another way");
    try expect_text(
        .{ .state = .sleeping, .wait_kind = .paused },
        .{},
        "idle: paused (manual)",
        "resume it (subagent.handoff{id=\"...\", restart=true, text=\"...\"})",
    );
    try expect_text(
        .{ .state = .sleeping, .wait_kind = .paused, .pause_cause = .host_restart },
        .{},
        "idle: paused (host_restart)",
        "resume it (subagent.handoff{id=\"...\", restart=true, text=\"...\"})",
    );
    try expect_text(
        .{ .state = .sleeping, .wait_kind = .message },
        .{},
        "idle: waiting_message",
        "a message wakes it (msg send)",
    );
    try expect_text(
        .{ .state = .failed, .cause = .overload },
        .{ .retrying = true },
        "queued: retry_wait (overload)",
        "the host resumes it after a backoff; cancel it to stop",
    );
}

test "subagents status: a step limit end is not a provider failure" {
    const wire = @import("wire.zig");
    const end: wire.End = .{
        .status = .failed,
        .text = "the turn reached its step limit",
        .end_cause = .step_limit,
    };
    const cause = end.cause();
    try testing.expectEqual(run_module.EndCause.step_limit, cause);
    try expect_text(
        .{ .state = .failed, .cause = cause },
        .{},
        "failed: step_limit",
        "resume it to continue (subagent.handoff{id=\"...\", restart=true, text=\"...\"})",
    );
    // Typed end_cause wins regardless of failure text; untyped text does not match step_limit.
    const typed_other_text: wire.End = .{
        .status = .failed,
        .text = "provider error 503",
        .end_cause = .step_limit,
    };
    try testing.expectEqual(run_module.EndCause.step_limit, typed_other_text.cause());
    const untyped: wire.End = .{ .status = .failed, .text = "the turn reached its step limit" };
    try testing.expectEqual(run_module.EndCause.provider, untyped.cause());
}

fn expect_text(run: Run, facts: Facts, text: []const u8, next_text: []const u8) !void {
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const status = status_of(&run, facts);
    try write_text(&w, &run, status);
    try testing.expectEqualStrings(text, w.buffered());
    try testing.expectEqualStrings(next_text, next(status.reason));
}
