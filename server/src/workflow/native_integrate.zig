//! Native Zig `integrate` and `lane_merge` workflows on `workflow_step`.
//!
//! Integration part (shared):
//!   merge (frozen tips merge in the warm integration clone; records candidate C and main M)
//!   -> fast_checks (fast checks of the project gate setting at C)
//!   -> ready (without the D1 publish delegation: stop here, `main` is not touched)
//!   -> approve (main approves the exact candidate SHA C; any other SHA is refused)
//!   -> publish (compare-and-swap fast-forward of `main` from M to C; refused when main moved)
//!   -> gate (full project gate on the published C)
//!   -> tag (`green/<C>` on green) or fix (red: no tag, one `fix` lane on route `urgent`)
//!
//! `lane_merge` runs `lane` first. With delegation it continues from the lane `ready` token
//! into the integration part for the lane tip; without delegation it stops at `ready`.
//! Every side effect is one journaled step: replay returns the journaled record and never calls
//! the host again for a done step.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const journal = @import("journal.zig");
const native = @import("native.zig");
const native_lane = @import("native_lane.zig");
const runtime = @import("runtime.zig");

const Runner = native.Runner;
const StepResult = native.StepResult;
const Outcome = native.Outcome;
const BlockCause = native.BlockCause;
const WorkEval = native.WorkEval;
const MergeTip = native.MergeTip;

/// Closed set of journaled integration stages.
pub const IntegrateStage = enum {
    merge,
    fast_checks,
    approve,
    publish,
    gate,
    tag,
};

const StageInput = struct {
    workflow: []const u8,
    stage: []const u8,
    candidate: []const u8 = "",
    base: []const u8 = "",
    tips: []const MergeTip = &.{},
};

const StageStatus = enum {
    ok,
    blocked,
};

const StageRecord = struct {
    status: []const u8 = "",
    cause: []const u8 = "",
    candidate: []const u8 = "",
    base: []const u8 = "",
    green: bool = false,
    exit_code: i32 = 0,
    detail: []const u8 = "",
    @"error": []const u8 = "",
};

const StageOutcome = union(enum) {
    ok: StageRecord,
    blocked: Outcome,
    wait: runtime.Wait,
    failed: []u8,
};

const SyncBegin = union(enum) {
    recorded: []const u8,
    run: struct {
        ref: journal.StepRef,
        attempt: u32,
    },
    failed: []u8,
};

/// Executes one replay pass of the native `lane_merge` workflow.
pub fn run_lane_merge(r: *Runner) Allocator.Error!StepResult {
    assert(r.opts.workflow == .lane_merge);
    return native_lane.run_with_policy(r, .{ .publish_after_ready = true });
}

/// Executes one replay pass of the native `integrate` workflow over `Options.merge_tips`.
pub fn run_integrate(r: *Runner) Allocator.Error!StepResult {
    assert(r.opts.workflow == .integrate);
    if (r.opts.merge_tips.len == 0) {
        return blocked_result(r, .invalid_config, "integrate needs at least one tip to merge");
    }
    for (r.opts.merge_tips) |tip| {
        if (tip.head.len == 0) {
            return blocked_result(r, .invalid_config, "integrate needs the head SHA of every tip");
        }
    }
    return run_integration(r, r.opts.merge_tips);
}

/// Continues a delegated `lane_merge` from the lane `ready` token at tip `work.head`.
pub fn publish_lane_tip(
    r: *Runner,
    work: WorkEval,
    checked_branch: []const u8,
) Allocator.Error!StepResult {
    assert(r.opts.publish_delegated);
    if (work.head.len == 0) {
        return blocked_result(r, .invalid_config, "lane_merge needs the lane tip SHA to merge");
    }
    const tips = try r.arena.alloc(MergeTip, 1);
    tips[0] = .{
        .branch = if (checked_branch.len > 0) checked_branch else work.branch,
        .head = work.head,
    };
    return run_integration(r, tips);
}

fn run_integration(r: *Runner, tips: []const MergeTip) Allocator.Error!StepResult {
    assert(tips.len > 0);
    const merged = switch (try run_merge_stage(r, tips)) {
        .ok => |rec| rec,
        .blocked => |o| return .{ .done = o },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };
    const candidate = merged.candidate;
    const base = merged.base;
    if (candidate.len == 0 or base.len == 0) {
        return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: journaled merge record has an empty candidate or base SHA",
        ) };
    }

    switch (try run_fast_checks_stage(r, candidate, base)) {
        .ok => {},
        .blocked => |o| return .{ .done = o },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    }

    if (!r.opts.publish_delegated) {
        return passed_result(r, try std.fmt.allocPrint(
            r.arena,
            "ready at {s}: merged {d} tip(s) on main {s}; fast checks passed; " ++
                "publish not delegated (D1), main not updated",
            .{ candidate, tips.len, base },
        ));
    }

    // Fail closed before the approval: never update main without the callbacks that must run
    // after the publish.
    if (r.opts.callbacks.update_main == null) {
        return blocked_result(r, .invalid_config, "update_main callback is required; " ++
            "main not updated");
    }
    if (r.opts.callbacks.run_gate == null) {
        return blocked_result(r, .no_checks, "no project gate configured; main not updated");
    }
    if (r.opts.callbacks.write_green_tag == null) {
        return blocked_result(r, .invalid_config, "write_green_tag callback is required; " ++
            "main not updated");
    }

    switch (try run_approve_stage(r, candidate, base, tips)) {
        .ok => {},
        .blocked => |o| return .{ .done = o },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    }

    switch (try run_publish_stage(r, candidate, base)) {
        .ok => {},
        .blocked => |o| return .{ .done = o },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    }

    const gate = switch (try run_gate_stage(r, candidate)) {
        .ok => |rec| rec,
        .blocked => |o| return .{ .done = o },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };

    if (!gate.green) return run_gate_fix(r, candidate, gate);

    const tag = switch (try run_tag_stage(r, candidate)) {
        .ok => |rec| rec,
        .blocked => |o| return .{ .done = o },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };
    return passed_result(r, try std.fmt.allocPrint(
        r.arena,
        "published {s} to main (was {s}); gate green; tag {s}",
        .{ candidate, base, tag.detail },
    ));
}

/// Red gate: no tag; one `fix` lane on route `urgent`, a new run per route fallback.
fn run_gate_fix(r: *Runner, candidate: []const u8, gate: StageRecord) Allocator.Error!StepResult {
    assert(!gate.green);
    const gate_detail = if (gate.detail.len > 0) gate.detail else "gate failed";
    const task = try std.fmt.allocPrint(
        r.arena,
        "Fix the red gate on main at {s} (exit {d}): {s}. Work on a new branch from {s}; " ++
            "do not update main.",
        .{ candidate, gate.exit_code, gate_detail, candidate },
    );
    const from_table = r.opts.route_table.get(.urgent);
    // `integrate` falls back to the subagent routes; `lane_merge` keeps its lane routes apart.
    const entries = if (from_table.len == 0 and r.opts.workflow == .integrate)
        r.opts.subagent_routes
    else
        from_table;
    const routes: native_lane.RouteList = .{
        .entries = entries,
        .fallback = .{ .model = r.opts.model, .effort = r.opts.effort },
    };
    const head = try std.fmt.allocPrint(
        r.arena,
        "gate red at {s} (exit {d}): {s}; no green tag",
        .{ candidate, gate.exit_code, gate_detail },
    );
    switch (try native_lane.run_work_loop(
        r,
        routes,
        .gate_fix,
        0,
        .fix,
        task,
        "gate-fix",
        true,
        candidate,
        "",
        false,
    )) {
        .done => |fix| {
            const fix_detail = if (fix.refused.len > 0)
                fix.refused
            else if (fix.result.len > 0)
                fix.result
            else
                fix.@"error";
            return blocked_result(r, .gate_red, try std.fmt.allocPrint(
                r.arena,
                "{s}; fix lane {s} ended {t}/{t}: {s}",
                .{ head, fix.child_id, fix.state, fix.report, fix_detail },
            ));
        },
        .blocked => |b| {
            var outcome = b;
            defer outcome.deinit(r.gpa);
            const detail = switch (outcome) {
                .blocked => |inner| try std.fmt.allocPrint(
                    r.arena,
                    "{s}; fix lane blocked {t}: {s}",
                    .{ head, inner.cause, inner.detail },
                ),
                .passed, .reviewed => head,
            };
            return blocked_result(r, .gate_red, detail);
        },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    }
}

fn run_merge_stage(r: *Runner, tips: []const MergeTip) Allocator.Error!StageOutcome {
    const input_json = try stage_input(r, .merge, "", "", tips);
    const ref = switch (try begin_sync_stage(r, .integrate, .merge, input_json)) {
        .recorded => |raw| return decode_stage_record(r, raw),
        .run => |run| run.ref,
        .failed => |msg| return .{ .failed = msg },
    };
    const merge_fn = r.opts.callbacks.merge_tips orelse {
        return end_stage_blocked(r, ref, .invalid_config, "merge_tips callback is required");
    };
    const tree_ctx = r.opts.callbacks.effective_tree_ctx();
    const res = merge_fn(tree_ctx, r.arena, .{ .tips = tips }) catch |err| {
        return fail_stage(r, ref, try std.fmt.allocPrint(
            r.arena,
            "workflow merge_tips failed: {t}",
            .{err},
        ));
    };
    return switch (res) {
        .conflict => |why| end_stage_blocked(
            r,
            ref,
            .merge_conflict,
            if (why.len > 0) why else "tips do not merge cleanly",
        ),
        .merged => |m| blk: {
            if (m.candidate.len == 0 or m.base.len == 0) {
                break :blk fail_stage(
                    r,
                    ref,
                    "workflow: merge_tips returned an empty candidate or base SHA",
                );
            }
            break :blk end_stage_ok(r, ref, .{ .candidate = m.candidate, .base = m.base });
        },
    };
}

fn run_fast_checks_stage(
    r: *Runner,
    candidate: []const u8,
    base: []const u8,
) Allocator.Error!StageOutcome {
    const input_json = try stage_input(r, .fast_checks, candidate, base, &.{});
    const ref = switch (try begin_sync_stage(r, .check, .fast_checks, input_json)) {
        .recorded => |raw| return decode_stage_record(r, raw),
        .run => |run| run.ref,
        .failed => |msg| return .{ .failed = msg },
    };
    const check_fn = r.opts.callbacks.run_fast_checks orelse {
        return end_stage_blocked(r, ref, .no_checks, "no project fast checks configured");
    };
    const res = check_fn(r.opts.callbacks.effective_tree_ctx(), r.arena, .{
        .candidate = candidate,
        .base = base,
    }) catch |err| {
        return fail_stage(r, ref, try std.fmt.allocPrint(
            r.arena,
            "workflow run_fast_checks failed: {t}",
            .{err},
        ));
    };
    return switch (res) {
        .passed => end_stage_ok(r, ref, .{ .candidate = candidate, .base = base }),
        .missing_config => end_stage_blocked(
            r,
            ref,
            .no_checks,
            "no project fast checks configured",
        ),
        .failed => |f| end_stage_blocked(
            r,
            ref,
            .check_failed,
            if (f.output.len > 0) f.output else try std.fmt.allocPrint(
                r.arena,
                "fast checks failed with exit code {d}",
                .{f.exit_code},
            ),
        ),
    };
}

fn run_approve_stage(
    r: *Runner,
    candidate: []const u8,
    base: []const u8,
    tips: []const MergeTip,
) Allocator.Error!StageOutcome {
    const input_json = try stage_input(r, .approve, candidate, base, &.{});
    const StepCall = struct { journal.StepRef, []const u8 };
    const advance = try r.advance_step(.decide, input_json);
    const ref, const recorded_call = @as(StepCall, switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done => return approved_record(
                r,
                try decode_stage_record(r, st.result orelse "{}"),
                candidate,
            ),
            .failed => return .{ .failed = try failed_step_message(r, st.result orelse "") },
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.child.len > 0) break :blk .{ step_ref, st.child };
                // Crash between `journal_begin` and `journal_child`: send again with the same
                // deterministic request id.
                switch (try retry_stage(r, step_ref, st.attempt, .approve)) {
                    .run => {},
                    .recorded => unreachable,
                    .failed => |msg| return .{ .failed = msg },
                }
                break :blk .{ step_ref, "" };
            },
        },
        .created => |created| .{ created, "" },
    });

    const send_fn = r.opts.callbacks.send_approval orelse {
        return end_stage_blocked(r, ref, .invalid_config, "approval callbacks are required");
    };
    const lookup_fn = r.opts.callbacks.lookup_approval orelse {
        return end_stage_blocked(r, ref, .invalid_config, "approval callbacks are required");
    };

    if (recorded_call.len == 0) {
        const request_id = try std.fmt.allocPrint(
            r.arena,
            "{s}.wf.{d}.approve",
            .{ r.opts.owner, ref.n },
        );
        const call_id = send_fn(r.opts.callbacks.ctx, r.arena, .{
            .request_id = request_id,
            .candidate = candidate,
            .base = base,
            .tips = tips,
        }) catch |err| {
            return fail_stage(r, ref, try std.fmt.allocPrint(
                r.arena,
                "workflow send_approval failed: {t}",
                .{err},
            ));
        };
        const id_text = try std.fmt.allocPrint(r.arena, "{d}", .{call_id});
        journal.journal_child(r.opts.db, ref, id_text) catch |err| {
            return .{ .failed = try std.fmt.allocPrint(
                r.gpa,
                "workflow journal_child failed: {t}",
                .{err},
            ) };
        };
        return .{ .wait = .{ .kind = .reply, .arg = try r.gpa.dupe(u8, id_text) } };
    }

    const call_id = std.fmt.parseInt(i64, recorded_call, 10) catch {
        return fail_stage(r, ref, "workflow: invalid journaled approval call id");
    };
    // A lookup error is transient: keep the step open so the next pass looks up again.
    const reply = lookup_fn(r.opts.callbacks.ctx, r.arena, call_id) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(
            r.gpa,
            "workflow lookup_approval failed: {t}",
            .{err},
        ) };
    };
    const answer = reply orelse {
        return .{ .wait = .{ .kind = .reply, .arg = try r.gpa.dupe(u8, recorded_call) } };
    };
    return switch (answer) {
        .rejected => |why| end_stage_blocked(
            r,
            ref,
            .approval_rejected,
            if (why.len > 0) why else "main rejected the candidate",
        ),
        .approved => |sha| if (sha.len == 0)
            end_stage_blocked(
                r,
                ref,
                .approval_mismatch,
                "main approved an empty SHA; main not updated",
            )
        else if (std.mem.eql(u8, sha, candidate))
            end_stage_ok(r, ref, .{ .candidate = candidate, .base = base, .detail = sha })
        else
            end_stage_blocked(r, ref, .approval_mismatch, try std.fmt.allocPrint(
                r.arena,
                "main approved {s}, but the candidate is {s}; main not updated",
                .{ sha, candidate },
            )),
    };
}

fn run_publish_stage(
    r: *Runner,
    candidate: []const u8,
    base: []const u8,
) Allocator.Error!StageOutcome {
    const input_json = try stage_input(r, .publish, candidate, base, &.{});
    const StepRun = struct { journal.StepRef, u32 };
    const begin = try begin_sync_stage(r, .integrate, .publish, input_json);
    const ref, const attempt = @as(StepRun, switch (begin) {
        .recorded => |raw| return decode_stage_record(r, raw),
        .run => |run| .{ run.ref, run.attempt },
        .failed => |msg| return .{ .failed = msg },
    });
    const update_fn = r.opts.callbacks.update_main orelse {
        return end_stage_blocked(
            r,
            ref,
            .publish_failed,
            "update_main callback is required; main not updated",
        );
    };
    const res = update_fn(r.opts.callbacks.effective_tree_ctx(), r.arena, .{
        .expected_old = base,
        .new = candidate,
    }) catch |err| {
        return fail_stage(r, ref, try std.fmt.allocPrint(
            r.arena,
            "workflow update_main failed: {t}",
            .{err},
        ));
    };
    return switch (res) {
        .updated => |head| if (head.len > 0 and std.mem.eql(u8, head, candidate))
            end_stage_ok(r, ref, .{ .candidate = candidate, .base = base })
        else
            end_stage_blocked(r, ref, .publish_failed, try std.fmt.allocPrint(
                r.arena,
                "main points at {s}, not the approved candidate {s}",
                .{ head, candidate },
            )),
        // A retry after a crash that followed a done compare-and-swap finds main at the
        // approved candidate: the publish already happened.
        .moved => |actual| if (attempt > 1 and actual.len > 0 and
            std.mem.eql(u8, actual, candidate))
            end_stage_ok(r, ref, .{ .candidate = candidate, .base = base })
        else
            end_stage_blocked(r, ref, .main_moved, try std.fmt.allocPrint(
                r.arena,
                "main moved from {s} to {s} before the update; " ++
                    "refused the fast-forward to {s}",
                .{ base, actual, candidate },
            )),
        .failed => |why| end_stage_blocked(
            r,
            ref,
            .publish_failed,
            if (why.len > 0) why else "main update failed",
        ),
    };
}

fn run_gate_stage(r: *Runner, sha: []const u8) Allocator.Error!StageOutcome {
    const input_json = try stage_input(r, .gate, sha, "", &.{});
    const ref = switch (try begin_sync_stage(r, .gate, .gate, input_json)) {
        .recorded => |raw| return decode_stage_record(r, raw),
        .run => |run| run.ref,
        .failed => |msg| return .{ .failed = msg },
    };
    const gate_fn = r.opts.callbacks.run_gate orelse {
        return end_stage_blocked(r, ref, .no_checks, "no project gate configured");
    };
    const res = gate_fn(r.opts.callbacks.effective_tree_ctx(), r.arena, sha) catch |err| {
        return fail_stage(r, ref, try std.fmt.allocPrint(
            r.arena,
            "workflow run_gate failed: {t}",
            .{err},
        ));
    };
    return switch (res) {
        .green => end_stage_ok(r, ref, .{ .candidate = sha, .green = true }),
        .red => |red| end_stage_ok(r, ref, .{
            .candidate = sha,
            .green = false,
            .exit_code = red.exit_code,
            .detail = red.detail,
        }),
        .missing_config => end_stage_blocked(r, ref, .no_checks, "no project gate configured"),
    };
}

fn run_tag_stage(r: *Runner, sha: []const u8) Allocator.Error!StageOutcome {
    const input_json = try stage_input(r, .tag, sha, "", &.{});
    const StepRun = struct { journal.StepRef, u32 };
    const ref, const attempt = @as(StepRun, switch (try begin_sync_stage(
        r,
        .gate,
        .tag,
        input_json,
    )) {
        .recorded => |raw| return decode_stage_record(r, raw),
        .run => |run| .{ run.ref, run.attempt },
        .failed => |msg| return .{ .failed = msg },
    });
    const tag_fn = r.opts.callbacks.write_green_tag orelse {
        return end_stage_blocked(r, ref, .invalid_config, "write_green_tag callback is required");
    };
    const res = tag_fn(r.opts.callbacks.effective_tree_ctx(), r.arena, sha) catch |err| {
        return fail_stage(r, ref, try std.fmt.allocPrint(
            r.arena,
            "workflow write_green_tag failed: {t}",
            .{err},
        ));
    };
    const expected = try std.fmt.allocPrint(r.arena, "green/{s}", .{sha});
    return switch (res) {
        .written => |tag| if (tag.len > 0 and std.mem.eql(u8, tag, expected))
            end_stage_ok(r, ref, .{ .candidate = sha, .green = true, .detail = tag })
        else
            end_stage_blocked(r, ref, .publish_failed, try std.fmt.allocPrint(
                r.arena,
                "host wrote tag '{s}', expected {s}",
                .{ tag, expected },
            )),
        // A retry after a crash that followed a done tag write finds the tag already there.
        .already_exists => |tag| if (attempt > 1 and tag.len > 0 and
            std.mem.eql(u8, tag, expected))
            end_stage_ok(r, ref, .{ .candidate = sha, .green = true, .detail = tag })
        else
            end_stage_blocked(r, ref, .publish_failed, try std.fmt.allocPrint(
                r.arena,
                "tag '{s}' already exists before the first write of {s}",
                .{ tag, expected },
            )),
        .failed => |why| end_stage_blocked(
            r,
            ref,
            .publish_failed,
            if (why.len > 0) why else "green tag write failed",
        ),
    };
}

fn stage_input(
    r: *Runner,
    stage: IntegrateStage,
    candidate: []const u8,
    base: []const u8,
    tips: []const MergeTip,
) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(r.arena, StageInput{
        .workflow = @tagName(r.opts.workflow),
        .stage = @tagName(stage),
        .candidate = candidate,
        .base = base,
        .tips = tips,
    }, .{});
}

fn begin_sync_stage(
    r: *Runner,
    verb: journal.Verb,
    stage: IntegrateStage,
    input_json: []const u8,
) Allocator.Error!SyncBegin {
    return switch (try r.advance_step(verb, input_json)) {
        .failed => |msg| .{ .failed = msg },
        .created => |ref| .{ .run = .{ .ref = ref, .attempt = 1 } },
        .existing => |st| switch (st.state) {
            .done => .{ .recorded = st.result orelse "{}" },
            .failed => .{ .failed = try failed_step_message(r, st.result orelse "") },
            .pending, .running => retry_stage(
                r,
                .{ .run = r.opts.owner, .n = st.n },
                st.attempt,
                stage,
            ),
        },
    };
}

/// Retries a step cut by a host restart in place, or fails it after `runtime.MAX_ATTEMPTS`.
fn retry_stage(
    r: *Runner,
    ref: journal.StepRef,
    attempt: u32,
    stage: IntegrateStage,
) Allocator.Error!SyncBegin {
    if (attempt >= runtime.MAX_ATTEMPTS) {
        const detail = try std.fmt.allocPrint(
            r.arena,
            "workflow: integrate {t} step exceeded max attempts after host restart",
            .{stage},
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
        return .{ .failed = try r.gpa.dupe(u8, detail) };
    }
    const next = journal.journal_retry(r.opts.db, ref, r.opts.now_ms) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(
            r.gpa,
            "workflow journal_retry failed: {t}",
            .{err},
        ) };
    };
    return .{ .run = .{ .ref = ref, .attempt = next } };
}

fn end_stage_ok(
    r: *Runner,
    ref: journal.StepRef,
    record: StageRecord,
) Allocator.Error!StageOutcome {
    var rec = record;
    rec.status = @tagName(StageStatus.ok);
    const record_json = try std.json.Stringify.valueAlloc(r.arena, rec, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(
            r.gpa,
            "workflow journal_end failed: {t}",
            .{err},
        ) };
    };
    return .{ .ok = rec };
}

fn end_stage_blocked(
    r: *Runner,
    ref: journal.StepRef,
    cause: BlockCause,
    detail: []const u8,
) Allocator.Error!StageOutcome {
    const record_json = try std.json.Stringify.valueAlloc(r.arena, StageRecord{
        .status = @tagName(StageStatus.blocked),
        .cause = @tagName(cause),
        .detail = detail,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(
            r.gpa,
            "workflow journal_end failed: {t}",
            .{err},
        ) };
    };
    return .{ .blocked = .{ .blocked = .{
        .cause = cause,
        .detail = try r.gpa.dupe(u8, detail),
    } } };
}

fn fail_stage(
    r: *Runner,
    ref: journal.StepRef,
    message: []const u8,
) Allocator.Error!StageOutcome {
    const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
        .ok = false,
        .@"error" = message,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{
        .failed = .{ .cause = .@"error", .result = fail_json },
    }, r.opts.now_ms) catch |err| {
        std.log.warn("workflow: journal_end on integrate error failed: {t}", .{err});
    };
    return .{ .failed = try r.gpa.dupe(u8, message) };
}

/// Message of a journaled failed step; a failed step never decodes as a stage record.
fn failed_step_message(r: *Runner, raw: []const u8) Allocator.Error![]u8 {
    const generic = "workflow: journaled integrate step failed";
    const rec = std.json.parseFromSliceLeaky(
        StageRecord,
        r.arena,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return r.gpa.dupe(u8, generic),
    };
    return r.gpa.dupe(u8, if (rec.@"error".len > 0) rec.@"error" else generic);
}

/// A replayed approval is valid only for the exact candidate of this run.
fn approved_record(
    r: *Runner,
    outcome: StageOutcome,
    candidate: []const u8,
) Allocator.Error!StageOutcome {
    switch (outcome) {
        .ok => |rec| {
            if (!std.mem.eql(u8, rec.candidate, candidate) or
                !std.mem.eql(u8, rec.detail, candidate))
            {
                return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: journaled approval does not match the candidate",
                ) };
            }
        },
        .blocked, .wait, .failed => {},
    }
    return outcome;
}

fn decode_stage_record(r: *Runner, raw: []const u8) Allocator.Error!StageOutcome {
    const rec = std.json.parseFromSliceLeaky(
        StageRecord,
        r.arena,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: invalid journaled integrate step record",
        ) },
    };
    if (rec.status.len == 0 and rec.@"error".len > 0) {
        return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
    }
    const status = std.meta.stringToEnum(StageStatus, rec.status) orelse {
        return .{ .failed = try r.gpa.dupe(u8, "workflow: unknown journaled integrate status") };
    };
    return switch (status) {
        .ok => .{ .ok = rec },
        .blocked => blk: {
            const cause = std.meta.stringToEnum(BlockCause, rec.cause) orelse {
                return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: unknown journaled integrate block cause",
                ) };
            };
            break :blk .{ .blocked = .{ .blocked = .{
                .cause = cause,
                .detail = try r.gpa.dupe(u8, rec.detail),
            } } };
        },
    };
}

fn blocked_result(r: *Runner, cause: BlockCause, detail: []const u8) Allocator.Error!StepResult {
    return .{ .done = .{ .blocked = .{
        .cause = cause,
        .detail = try r.gpa.dupe(u8, detail),
    } } };
}

fn passed_result(r: *Runner, summary: []const u8) Allocator.Error!StepResult {
    return .{ .done = .{ .passed = try r.gpa.dupe(u8, summary) } };
}
