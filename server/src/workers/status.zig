//! How a worker is, for its parent, the user and the app: a phase (the top state) and a
//! reason in that phase. The host computes it from the run row and the facts only it has
//! (a planned retry, a call to the parent, the start's git work). Pure: no store, no clock.

const Status = @This();

const std = @import("std");
const run_module = @import("run.zig");
const Run = run_module.Run;

phase: Phase,
reason: Reason,

pub const Phase = enum { queued, running, idle, blocked, done, failed };

pub const Reason = enum {
    // queued: no process yet
    /// Its first start.
    new,
    /// A workers-at-once limit holds it.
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
    // idle: no process; it waits for something
    waiting_message,
    waiting_reply,
    waiting_worker,
    waiting_children,
    waiting_timer,
    /// The app quit with "stop and save": only a resume wakes it.
    paused,
    /// Its turn ended without report{} after the one nudge: its parent decides.
    no_report,
    /// A limit plugin holds it until a person resumes it; `error` holds the reason.
    limit_hold,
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
    other,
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

/// A run that should end with report{}: a plan step's worker, or a task that asks for it.
/// A consultant answers its caller instead.
pub fn report_expected(run: *const Run) bool {
    if (run.agent == .consultant) return false;
    return (run.plan > 0 and run.step > 0) or std.mem.find(u8, run.task, "report{") != null;
}

pub fn status_of(run: *const Run, facts: Facts) Status {
    return switch (run.state) {
        .queued => if (run.wait_kind == .limit)
            .{ .phase = .queued, .reason = .limit_hold }
        else if (facts.preparing)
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
        else if (run.activity == .retry)
            .retrying_provider
        else if (run.nudged)
            .report_nudge
        else
            .working },
        .sleeping => switch (run.wait_kind) {
            .paused => .{ .phase = .idle, .reason = .paused },
            .reply => if (facts.asks_parent) .{
                .phase = .blocked,
                .reason = .needs_answer,
            } else .{ .phase = .idle, .reason = .waiting_reply },
            .worker => .{ .phase = .idle, .reason = .waiting_worker },
            .children => .{ .phase = .idle, .reason = .waiting_children },
            .timer => .{ .phase = .idle, .reason = .waiting_timer },
            .none, .message => .{ .phase = .idle, .reason = .waiting_message },
            .limit => .{ .phase = .blocked, .reason = .limit_hold },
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
        .none, .done, .other => switch (run.state) {
            .cancelled => .cancelled,
            .died => .crash,
            else => .other,
        },
    };
}

const testing = std.testing;

test "workers status: the status table" {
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
            .wait_kind = .worker,
        }, .phase = .idle, .reason = .waiting_worker },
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
            .agent = .consultant,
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
            .phase = .blocked,
            .reason = .limit_hold,
        },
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
