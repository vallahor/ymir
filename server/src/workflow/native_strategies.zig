//! Native Zig S6 strategy workflows: `review`, `review_panel`, `finding`, `finding_fan`,
//! `design`, and `docs` backed by `workflow_step`.
//!
//! All closed sets use Zig enums and tagged unions. Provider/model names are never hardcoded;
//! routes are resolved exclusively from `Options.route_table`, `Options.subagent_routes`, or
//! explicit `Options.model` / `Options.effort`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const branch_ledger = @import("../subagent/branch_ledger.zig");
const run_module = @import("../subagent/run.zig");
const strategy = @import("../subagent/strategy.zig");
const journal = @import("journal.zig");
const native = @import("native.zig");
const native_lane = @import("native_lane.zig");
const runtime = @import("runtime.zig");

const Runner = native.Runner;
const StepResult = native.StepResult;
const Outcome = native.Outcome;
const BlockCause = native.BlockCause;
const ActiveRoute = native.ActiveRoute;
const WorkRecord = native.WorkRecord;
const WorkEval = native.WorkEval;
const WorkStepOutcome = native.WorkStepOutcome;
const WorkLoopOutcome = native.WorkLoopOutcome;

const RouteList = struct {
    entries: []const strategy.RouteEntry,
    fallback: ActiveRoute,

    fn count(list: RouteList) usize {
        return if (list.entries.len > 0) list.entries.len else 1;
    }

    fn at(list: RouteList, index: usize) ActiveRoute {
        if (list.entries.len > 0) {
            assert(index < list.entries.len);
            const entry = list.entries[index];
            return .{ .model = entry.model, .effort = entry.effort };
        }
        assert(index == 0);
        return list.fallback;
    }
};

fn resolve_role_routes(opts: native.Options, role: strategy.RouteRole) RouteList {
    const fallback: ActiveRoute = .{ .model = opts.model, .effort = opts.effort };
    const from_table = opts.route_table.get(role);
    if (from_table.len > 0) {
        return .{ .entries = from_table, .fallback = fallback };
    }
    if (opts.subagent_routes.len > 0) {
        return .{ .entries = opts.subagent_routes, .fallback = fallback };
    }
    return .{ .entries = &.{}, .fallback = fallback };
}

const StrategyWorkInput = struct {
    workflow: []const u8,
    stage: []const u8,
    kind: []const u8,
    task: []const u8,
    name: []const u8,
    model: []const u8,
    effort: []const u8 = "",
    handoff: []const u8 = "",
    worktree: bool = false,
    group: []const u8,
    route_index: usize = 0,
    quota_wait: u32 = 0,
};

const FanMemberInput = struct {
    workflow: []const u8,
    stage: []const u8,
    member_index: usize,
    label: []const u8,
    tip: []const u8 = "",
    kind: []const u8,
    task: []const u8,
    name: []const u8,
    model: []const u8,
    effort: []const u8 = "",
    handoff: []const u8 = "",
    worktree: bool = false,
    group: []const u8,
    route_index: usize = 0,
    quota_wait: u32 = 0,
};

const MemberSleepInput = struct {
    workflow: []const u8,
    stage: []const u8 = "member_sleep",
    member_index: usize,
    child_id: []const u8,
    quota_wait: u32,
    reset_at_ms: ?i64 = null,
};

const FanCancelPlanInput = struct {
    workflow: []const u8,
    stage: []const u8 = "cancel_plan",
    policy: []const u8,
};

const FanCancelPlanRecord = struct {
    failed_index: usize = 0,
    failed_child: []const u8 = "",
    detail: []const u8 = "",
    targets: []const []const u8 = &.{},
    @"error": []const u8 = "",
};

const FanCancelMemberInput = struct {
    workflow: []const u8,
    stage: []const u8 = "cancel_member",
    policy: []const u8,
    child_id: []const u8,
};

const FanCancelMemberRecord = struct {
    child_id: []const u8 = "",
    skipped_terminal: bool = false,
    @"error": []const u8 = "",
};

const CancelPlan = struct {
    failed_index: usize,
    failed_child: []const u8,
    detail: []const u8,
    targets: []const []const u8,
};

const CancelPlanLookup = union(enum) {
    none: void,
    ready: CancelPlan,
    failed: []u8,
};

const PersistCancelPlanOutcome = union(enum) {
    ready: CancelPlan,
    failed: []u8,
};

const VerifierInput = struct {
    workflow: []const u8,
    stage: []const u8 = "verify",
    child_id: []const u8,
    command: []const u8,
};

const VerifierRecordStatus = enum {
    ran,
    missing_config,
};

const VerifierRecord = struct {
    status: []const u8 = "",
    command: []const u8 = "",
    exit_code: i32 = 0,
    tail: []const u8 = "",
    detail: []const u8 = "",
    @"error": []const u8 = "",
};

const VerifierStepOutcome = union(enum) {
    ran: struct {
        command: []const u8,
        exit_code: i32,
        tail: []const u8,
    },
    blocked: Outcome,
    failed: []u8,
};

const EnsureChildResult = union(enum) {
    started: struct {
        child_id: []const u8,
        status: ?runtime.ChildStatus,
    },
    refused: WorkEval,
    failed: []u8,
};

const FanSlotState = union(enum) {
    live: []const u8,
    finished: WorkEval,
};

const FanMemberOutcome = union(enum) {
    slot: FanSlotState,
    failed: []u8,
};

const PanelMemberState = union(enum) {
    live: []const u8,
    sleeping: i64,
    finished: WorkEval,
    quota_exhausted: struct {
        child_id: []const u8,
        detail: []const u8,
    },
};

const PanelMemberOutcome = union(enum) {
    member: PanelMemberState,
    failed: []u8,
};

const MemberSleepOutcome = union(enum) {
    done: void,
    sleeping: i64,
    failed: []u8,
};

/// Executes the `review` strategy: one read-only reviewer on `think` with S4 route fallback.
pub fn run_review(r: *Runner) Allocator.Error!StepResult {
    const routes = resolve_role_routes(r.opts, .think);
    const task = try build_single_review_task(r.arena, r.opts.task, r.opts.review_tip);
    const name = if (r.opts.name.len > 0) r.opts.name else "review";

    const work = switch (try run_readonly_work_loop(
        r,
        routes,
        "review",
        .review,
        .review,
        task,
        name,
    )) {
        .done => |w| w,
        .blocked => |b| return .{ .done = b },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };

    if (work.refused.len > 0) {
        return blocked_result(r.gpa, .review_failed, work.refused);
    }
    switch (work.state) {
        .done => {},
        .failed, .cancelled, .died, .queued, .running, .sleeping => {
            const detail = first_non_empty(work.@"error", work.result, @tagName(work.state));
            return blocked_result(r.gpa, .review_failed, detail);
        },
    }

    const verdict = work.verdict orelse {
        return blocked_result(r.gpa, .review_failed, "reviewer did not return a typed verdict");
    };

    var blockers_arena: std.ArrayList([]const u8) = .empty;
    if (verdict == .changes) {
        const raw = first_non_empty(work.result, work.answer, "");
        try collect_blockers(r.arena, &blockers_arena, raw);
    }
    const owned_blockers = try native.dupe_strings(r.gpa, blockers_arena.items);
    errdefer native.free_strings(r.gpa, owned_blockers);

    const summary_src = first_non_empty(work.result, work.answer, @tagName(verdict));
    const owned_summary = try r.gpa.dupe(u8, summary_src);
    return .{ .done = .{ .reviewed = .{
        .verdict = verdict,
        .blockers = owned_blockers,
        .summary = owned_summary,
    } } };
}

/// Executes the `review_panel` strategy: fan-out of up to 3 read-only reviewers on `think`
/// with per-member S4 route fallback, `one_for_all` failure cancellation, and deduplicated
/// blocker merge.
pub fn run_review_panel(r: *Runner) Allocator.Error!StepResult {
    const scopes = if (r.opts.review_scopes.len > 0)
        r.opts.review_scopes
    else
        &native.DEFAULT_REVIEW_PANEL_SCOPES;
    if (scopes.len > native.MAX_REVIEW_PANEL_MEMBERS) {
        return blocked_result(
            r.gpa,
            .invalid_config,
            "review_panel supports at most 3 scopes",
        );
    }
    assert(scopes.len > 0 and scopes.len <= native.MAX_REVIEW_PANEL_MEMBERS);

    // If a cancel plan was already durably persisted before a crash, replay that exact plan
    // instead of recomputing failure from potentially already-cancelled lower-index members.
    switch (try find_existing_cancel_plan(r, .one_for_all)) {
        .none => {},
        .ready => |plan| return execute_cancel_plan(
            r,
            .one_for_all,
            .panel_member_failed,
            plan,
        ),
        .failed => |msg| return .{ .failed = msg },
    }

    const routes = resolve_role_routes(r.opts, .think);

    var slots: [native.MAX_REVIEW_PANEL_MEMBERS]PanelMemberState = undefined;
    for (scopes, 0..) |scope, idx| {
        const label = @tagName(scope);
        const child_name = try std.fmt.allocPrint(r.arena, "review-{s}", .{label});
        const member_task = try build_panel_review_task(
            r.arena,
            scope,
            r.opts.review_tip,
            r.opts.task,
        );
        slots[idx] = switch (try run_panel_member_loop(
            r,
            routes,
            idx,
            label,
            r.opts.review_tip,
            member_task,
            child_name,
        )) {
            .member => |m| m,
            .failed => |msg| return .{ .failed = msg },
        };
    }

    // GroupPolicy.one_for_all: any member failure after route fallback cancels all live siblings.
    for (slots[0..scopes.len], 0..) |slot, idx| {
        const failure: ?struct { child_id: []const u8, detail: []const u8 } = switch (slot) {
            .live, .sleeping => null,
            .quota_exhausted => |qe| .{ .child_id = qe.child_id, .detail = qe.detail },
            .finished => |eval| if (try panel_member_failure_detail(
                r.arena,
                scopes[idx],
                eval,
            )) |detail|
                .{ .child_id = eval.child_id, .detail = detail }
            else
                null,
        };
        if (failure) |fail| {
            const targets = try collect_panel_cancel_targets(r.arena, slots[0..scopes.len], idx);
            return run_fan_cancel_step(
                r,
                .one_for_all,
                .panel_member_failed,
                idx,
                fail.child_id,
                fail.detail,
                targets,
            );
        }
    }

    var has_live = false;
    var earliest_sleep_ms: ?i64 = null;
    for (slots[0..scopes.len]) |slot| {
        switch (slot) {
            .live => has_live = true,
            .sleeping => |until_ms| {
                earliest_sleep_ms = if (earliest_sleep_ms) |cur|
                    @min(cur, until_ms)
                else
                    until_ms;
            },
            .finished, .quota_exhausted => {},
        }
    }
    if (has_live) {
        return .{ .wait = .{
            .kind = .children,
            .arg = try r.gpa.dupe(u8, ""),
            .until_ms = 0,
        } };
    }
    if (earliest_sleep_ms) |until_ms| {
        return .{ .wait = .{
            .kind = .timer,
            .arg = try r.gpa.dupe(u8, ""),
            .until_ms = until_ms,
        } };
    }

    // All members finished cleanly with typed verdicts: merge verdict and deduplicate blockers.
    var merged_verdict: branch_ledger.Verdict = .approve;
    var changes_count: usize = 0;
    var blockers: std.ArrayList([]const u8) = .empty;
    for (slots[0..scopes.len]) |slot| {
        const eval = slot.finished;
        const verdict = eval.verdict.?;
        switch (verdict) {
            .approve => {},
            .changes => {
                merged_verdict = .changes;
                changes_count += 1;
                const raw = first_non_empty(eval.result, eval.answer, "");
                try collect_blockers(r.arena, &blockers, raw);
            },
        }
    }

    const owned_blockers = try native.dupe_strings(r.gpa, blockers.items);
    errdefer native.free_strings(r.gpa, owned_blockers);

    const summary = switch (merged_verdict) {
        .approve => try std.fmt.allocPrint(
            r.gpa,
            "review_panel approve ({d}/{d} scopes)",
            .{ scopes.len, scopes.len },
        ),
        .changes => try std.fmt.allocPrint(
            r.gpa,
            "review_panel changes ({d}/{d} scopes requested changes, {d} blockers)",
            .{ changes_count, scopes.len, owned_blockers.len },
        ),
    };
    return .{ .done = .{ .reviewed = .{
        .verdict = merged_verdict,
        .blockers = owned_blockers,
        .summary = summary,
    } } };
}

/// Executes the `finding` strategy: one read-only subagent on `think`, plus an optional
/// deterministic verifier command whose exit code and tail attach without another model turn.
pub fn run_finding(r: *Runner) Allocator.Error!StepResult {
    const routes = resolve_role_routes(r.opts, .think);
    const name = if (r.opts.name.len > 0) r.opts.name else "finding";

    const work = switch (try run_readonly_work_loop(
        r,
        routes,
        "finding",
        .investigate,
        .investigate,
        r.opts.task,
        name,
    )) {
        .done => |w| w,
        .blocked => |b| return .{ .done = b },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };

    if (try blocked_from_subagent(r.gpa, work, .subagent_failed)) |blocked| {
        return .{ .done = blocked };
    }

    const finding_text = first_non_empty(work.result, work.answer, "finding complete");
    const verifier_cmd = std.mem.trim(u8, r.opts.verifier_command, " \t\r\n");
    if (verifier_cmd.len == 0) {
        return .{ .done = .{ .passed = try r.gpa.dupe(u8, finding_text) } };
    }

    const verified = switch (try run_verifier_step(r, work, verifier_cmd)) {
        .ran => |v| v,
        .blocked => |b| return .{ .done = b },
        .failed => |msg| return .{ .failed = msg },
    };

    const summary = if (verified.tail.len > 0)
        try std.fmt.allocPrint(
            r.gpa,
            "{s}\n\nverifier `{s}` exit {d}:\n{s}",
            .{ finding_text, verified.command, verified.exit_code, verified.tail },
        )
    else
        try std.fmt.allocPrint(
            r.gpa,
            "{s}\n\nverifier `{s}` exit {d}",
            .{ finding_text, verified.command, verified.exit_code },
        );
    return .{ .done = .{ .passed = summary } };
}

/// Executes the `finding_fan` strategy: up to 4 read-only `exec` sub-question subagents with
/// `rest_for_one` failure cancellation, followed by one `think` synthesis subagent after all
/// sub-question answers are collected.
pub fn run_finding_fan(r: *Runner) Allocator.Error!StepResult {
    const questions = r.opts.sub_questions;
    if (questions.len == 0) {
        return blocked_result(
            r.gpa,
            .invalid_config,
            "finding_fan requires at least 1 sub-question",
        );
    }
    if (questions.len > native.MAX_FINDING_FAN_MEMBERS) {
        return blocked_result(
            r.gpa,
            .invalid_config,
            "finding_fan supports at most 4 sub-questions",
        );
    }

    switch (try find_existing_cancel_plan(r, .rest_for_one)) {
        .none => {},
        .ready => |plan| return execute_cancel_plan(
            r,
            .rest_for_one,
            .fan_member_failed,
            plan,
        ),
        .failed => |msg| return .{ .failed = msg },
    }

    const exec_routes = resolve_role_routes(r.opts, .exec);
    const exec_route = exec_routes.at(0);

    var slots: [native.MAX_FINDING_FAN_MEMBERS]FanSlotState = undefined;
    for (questions, 0..) |question, idx| {
        const label = try std.fmt.allocPrint(r.arena, "q{d}", .{idx + 1});
        const child_name = try std.fmt.allocPrint(r.arena, "finding-q{d}", .{idx + 1});
        const member_task = try build_sub_question_task(r.arena, r.opts.task, idx + 1, question);
        slots[idx] = switch (try run_fan_member_step(
            r,
            .investigate,
            "sub_question",
            idx,
            label,
            "",
            .investigate,
            member_task,
            child_name,
            exec_route,
        )) {
            .slot => |s| s,
            .failed => |msg| return .{ .failed = msg },
        };
    }

    // GroupPolicy.rest_for_one: failure of member k cancels later dependent members (j > k).
    for (slots[0..questions.len], 0..) |slot, idx| {
        switch (slot) {
            .live => {},
            .finished => |eval| {
                if (fan_subagent_failure_detail(eval)) |detail| {
                    const targets = try collect_fan_cancel_targets(
                        r.arena,
                        .rest_for_one,
                        slots[0..questions.len],
                        idx,
                    );
                    return run_fan_cancel_step(
                        r,
                        .rest_for_one,
                        .fan_member_failed,
                        idx,
                        eval.child_id,
                        detail,
                        targets,
                    );
                }
            },
        }
    }

    // Do NOT start synthesis while any sub-question subagent is still live.
    for (slots[0..questions.len]) |slot| {
        if (slot == .live) {
            return .{ .wait = .{
                .kind = .children,
                .arg = try r.gpa.dupe(u8, ""),
                .until_ms = 0,
            } };
        }
    }

    // All sub-questions finished cleanly: collect answers and start one `think` synthesis subagent.
    var answers: [native.MAX_FINDING_FAN_MEMBERS][]const u8 = undefined;
    for (slots[0..questions.len], 0..) |slot, idx| {
        const eval = slot.finished;
        answers[idx] = first_non_empty(eval.answer, eval.result, "no answer");
    }

    const synthesis_task = try build_synthesis_task(
        r.arena,
        r.opts.task,
        questions,
        answers[0..questions.len],
    );
    const think_routes = resolve_role_routes(r.opts, .think);
    const synth_work = switch (try run_readonly_work_loop(
        r,
        think_routes,
        "synthesis",
        .investigate,
        .investigate,
        synthesis_task,
        "finding-synthesis",
    )) {
        .done => |w| w,
        .blocked => |b| return .{ .done = b },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };

    if (try blocked_from_subagent(r.gpa, synth_work, .synthesis_failed)) |blocked| {
        return .{ .done = blocked };
    }
    const summary = first_non_empty(synth_work.result, synth_work.answer, "synthesis complete");
    return .{ .done = .{ .passed = try r.gpa.dupe(u8, summary) } };
}

/// Executes the `design` strategy: delegates to `lane` rules with role `think`, project doc check,
/// no red/green requirement, always 1 review round on `think`, and surfaced open user decisions.
pub fn run_design(r: *Runner) Allocator.Error!StepResult {
    return native_lane.run_with_policy(r, .{
        .default_work_role = .think,
        .effective_kind = .design,
        .require_red_green = false,
        .always_review = true,
        .surface_open_decisions = true,
    });
}

/// Executes the `docs` strategy: delegates to `lane` rules with role `exec`, project doc check,
/// no red/green requirement, and review only when the diff is risky.
pub fn run_docs(r: *Runner) Allocator.Error!StepResult {
    return native_lane.run_with_policy(r, .{
        .default_work_role = .exec,
        .effective_kind = .docs,
        .require_red_green = false,
        .always_review = false,
        .surface_open_decisions = false,
    });
}

fn first_non_empty(a: []const u8, b: []const u8, fallback: []const u8) []const u8 {
    if (a.len > 0) return a;
    if (b.len > 0) return b;
    return fallback;
}

fn blocked_result(
    gpa: Allocator,
    cause: BlockCause,
    detail: []const u8,
) Allocator.Error!StepResult {
    return .{ .done = .{ .blocked = .{
        .cause = cause,
        .detail = try gpa.dupe(u8, detail),
    } } };
}

fn blocked_from_subagent(
    gpa: Allocator,
    work: WorkEval,
    fail_cause: BlockCause,
) Allocator.Error!?Outcome {
    if (work.refused.len > 0) {
        return .{ .blocked = .{
            .cause = .refused,
            .detail = try gpa.dupe(u8, work.refused),
        } };
    }
    switch (work.state) {
        .done => {},
        .failed, .cancelled, .died, .queued, .running, .sleeping => {
            const detail = first_non_empty(work.@"error", work.result, @tagName(work.state));
            return .{ .blocked = .{
                .cause = fail_cause,
                .detail = try gpa.dupe(u8, detail),
            } };
        },
    }
    return switch (work.report) {
        .pass => null,
        .issues, .blocked, .none => blk: {
            const detail = first_non_empty(work.result, work.@"error", @tagName(work.report));
            const cause: BlockCause = if (fail_cause == .synthesis_failed)
                .synthesis_failed
            else
                .subagent_issues;
            break :blk .{ .blocked = .{
                .cause = cause,
                .detail = try gpa.dupe(u8, detail),
            } };
        },
    };
}

fn panel_member_failure_detail(
    arena: Allocator,
    scope: native.ReviewScope,
    eval: WorkEval,
) Allocator.Error!?[]u8 {
    if (eval.refused.len > 0) {
        return try std.fmt.allocPrint(
            arena,
            "review_panel {s} refused: {s}",
            .{ @tagName(scope), eval.refused },
        );
    }
    switch (eval.state) {
        .done => {},
        .failed, .cancelled, .died, .queued, .running, .sleeping => {
            const raw = first_non_empty(eval.@"error", eval.result, @tagName(eval.state));
            return try std.fmt.allocPrint(
                arena,
                "review_panel {s} failed: {s}",
                .{ @tagName(scope), raw },
            );
        },
    }
    if (eval.verdict == null) {
        return try std.fmt.allocPrint(
            arena,
            "review_panel {s} did not return a typed verdict",
            .{@tagName(scope)},
        );
    }
    return null;
}

fn fan_subagent_failure_detail(eval: WorkEval) ?[]const u8 {
    if (eval.refused.len > 0) return eval.refused;
    switch (eval.state) {
        .done => {},
        .failed, .cancelled, .died, .queued, .running, .sleeping => {
            return first_non_empty(eval.@"error", eval.result, @tagName(eval.state));
        },
    }
    return switch (eval.report) {
        .pass => null,
        .issues, .blocked, .none => first_non_empty(
            eval.result,
            eval.@"error",
            @tagName(eval.report),
        ),
    };
}

fn build_single_review_task(
    arena: Allocator,
    task: []const u8,
    tip: []const u8,
) Allocator.Error![]const u8 {
    if (tip.len == 0) return task;
    if (task.len == 0) {
        return std.fmt.allocPrint(arena, "Review tip {s}.", .{tip});
    }
    return std.fmt.allocPrint(arena, "Review tip {s}: {s}", .{ tip, task });
}

fn build_panel_review_task(
    arena: Allocator,
    scope: native.ReviewScope,
    tip: []const u8,
    task: []const u8,
) Allocator.Error![]const u8 {
    const scope_name = @tagName(scope);
    if (tip.len > 0 and task.len > 0) {
        return std.fmt.allocPrint(
            arena,
            "Review scope `{s}` at tip {s}: {s}",
            .{ scope_name, tip, task },
        );
    }
    if (tip.len > 0) {
        return std.fmt.allocPrint(arena, "Review scope `{s}` at tip {s}.", .{ scope_name, tip });
    }
    if (task.len > 0) {
        return std.fmt.allocPrint(arena, "Review scope `{s}`: {s}", .{ scope_name, task });
    }
    return std.fmt.allocPrint(arena, "Review scope `{s}`.", .{scope_name});
}

fn build_sub_question_task(
    arena: Allocator,
    overall_task: []const u8,
    index_1: usize,
    question: []const u8,
) Allocator.Error![]const u8 {
    if (overall_task.len == 0) {
        return std.fmt.allocPrint(arena, "Sub-question {d}: {s}", .{ index_1, question });
    }
    return std.fmt.allocPrint(
        arena,
        "Investigation: {s}\nSub-question {d}: {s}",
        .{ overall_task, index_1, question },
    );
}

fn build_synthesis_task(
    arena: Allocator,
    overall_task: []const u8,
    questions: []const []const u8,
    answers: []const []const u8,
) Allocator.Error![]const u8 {
    assert(questions.len == answers.len);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "Synthesize findings");
    if (overall_task.len > 0) {
        try out.appendSlice(arena, " for: ");
        try out.appendSlice(arena, overall_task);
    }
    try out.appendSlice(arena, "\n\nSub-question answers:");
    for (questions, answers, 0..) |q, a, i| {
        const block = try std.fmt.allocPrint(
            arena,
            "\n{d}. Question: {s}\n   Answer: {s}",
            .{ i + 1, q, a },
        );
        try out.appendSlice(arena, block);
    }
    return out.items;
}

/// Parses newline- or bullet-delimited blockers and appends unique entries in order.
pub fn collect_blockers(
    arena: Allocator,
    out: *std.ArrayList([]const u8),
    raw: []const u8,
) Allocator.Error!void {
    if (raw.len == 0) return;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        var trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
            trimmed = std.mem.trim(u8, trimmed[2..], " \t");
        }
        if (trimmed.len == 0) continue;
        var seen = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            try out.append(arena, trimmed);
        }
    }
}

fn run_readonly_work_loop(
    r: *Runner,
    routes: RouteList,
    stage: []const u8,
    verb: journal.Verb,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
) Allocator.Error!WorkLoopOutcome {
    const routes_len = routes.count();
    assert(routes_len > 0);
    const max_iterations = routes_len * (native.MAX_QUOTA_WAITS + 1);

    var route_index: usize = 0;
    var quota_waits: u32 = 0;
    var handoff: []const u8 = "";

    var iteration: usize = 0;
    while (iteration < max_iterations) : (iteration += 1) {
        const route = routes.at(route_index);
        const work = switch (try run_readonly_child_step(
            r,
            stage,
            verb,
            kind,
            task,
            name,
            route,
            route_index,
            quota_waits,
            handoff,
        )) {
            .done => |w| w,
            .wait => |w| return .{ .wait = w },
            .failed => |msg| return .{ .failed = msg },
        };

        if (work.refused.len > 0 or
            !native.fallback_for_cause(work.end_cause, work.content_flagged))
        {
            return .{ .done = work };
        }

        if (work.answer.len > 0) {
            handoff = work.answer;
        }

        if (route_index + 1 < routes_len) {
            route_index += 1;
            continue;
        }

        if (quota_waits >= native.MAX_QUOTA_WAITS) {
            const detail = first_non_empty(
                work.@"error",
                work.result,
                "all subagent routes exhausted after quota waits",
            );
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

fn run_readonly_child_step(
    r: *Runner,
    stage: []const u8,
    verb: journal.Verb,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
    route: ActiveRoute,
    route_index: usize,
    quota_wait: u32,
    handoff: []const u8,
) Allocator.Error!WorkStepOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, StrategyWorkInput{
        .workflow = @tagName(r.opts.workflow),
        .stage = stage,
        .kind = @tagName(kind),
        .task = task,
        .name = name,
        .model = route.model,
        .effort = route.effort_name(),
        .handoff = handoff,
        .worktree = false,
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
                    return .{ .failed = try r.gpa.dupe(
                        u8,
                        "workflow: invalid journaled strategy work record",
                    ) };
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
    const req_id = std.fmt.bufPrint(&req_buf, "wf.{d}.{d}", .{ ref.n, attempt }) catch unreachable;
    var id_buf: [19]u8 = undefined;
    const derived_id = run_module.request_run_id(&id_buf, r.opts.owner, req_id);

    const child_id: []const u8, const initial_status: ?runtime.ChildStatus =
        if (recorded_child.len > 0)
            .{ recorded_child, null }
        else switch (try ensure_readonly_child_started(
            r,
            ref,
            derived_id,
            req_id,
            input_json,
            kind,
            task,
            name,
            route,
            handoff,
        )) {
            .started => |s| .{ s.child_id, s.status },
            .refused => |eval| return .{ .done = eval },
            .failed => |msg| return .{ .failed = msg },
        };

    const status = initial_status orelse blk: {
        const looked = r.opts.callbacks.lookup_child(
            r.opts.callbacks.ctx,
            r.arena,
            child_id,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow lookup_child failed: {t}", .{err});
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

    return finish_child_step(r, ref, status);
}

fn find_keyed_step(
    r: *const Runner,
    verb: journal.Verb,
    input_json: []const u8,
) ?journal.Step {
    var hash_buf: [16]u8 = undefined;
    const args_hash = journal.hash_args(input_json, &hash_buf);
    for (r.steps) |st| {
        if (st.verb == verb and
            std.mem.eql(u8, st.args_hash, args_hash) and
            std.mem.eql(u8, st.input, input_json))
        {
            return st;
        }
    }
    return null;
}

fn advance_keyed_step(
    r: *Runner,
    verb: journal.Verb,
    input_json: []const u8,
) Allocator.Error!native.StepAdvance {
    if (find_keyed_step(r, verb, input_json)) |existing| {
        return .{ .existing = existing };
    }
    const ref = journal.journal_begin(
        r.opts.db,
        r.opts.owner,
        verb,
        input_json,
        r.opts.now_ms,
    ) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_begin failed: {t}", .{err});
        return .{ .failed = msg };
    };
    return .{ .created = ref };
}

fn run_panel_member_loop(
    r: *Runner,
    routes: RouteList,
    member_index: usize,
    label: []const u8,
    tip: []const u8,
    task: []const u8,
    name: []const u8,
) Allocator.Error!PanelMemberOutcome {
    const routes_len = routes.count();
    assert(routes_len > 0);
    const max_iterations = routes_len * (native.MAX_QUOTA_WAITS + 1);

    var route_index: usize = 0;
    var quota_waits: u32 = 0;
    var handoff: []const u8 = "";

    var iteration: usize = 0;
    while (iteration < max_iterations) : (iteration += 1) {
        const route = routes.at(route_index);
        const work = switch (try run_panel_member_attempt(
            r,
            member_index,
            label,
            tip,
            task,
            name,
            route,
            route_index,
            quota_waits,
            handoff,
        )) {
            .slot => |slot| switch (slot) {
                .live => |child_id| return .{ .member = .{ .live = child_id } },
                .finished => |eval| eval,
            },
            .failed => |msg| return .{ .failed = msg },
        };

        if (work.refused.len > 0 or
            !native.fallback_for_cause(work.end_cause, work.content_flagged))
        {
            return .{ .member = .{ .finished = work } };
        }

        if (work.answer.len > 0) {
            handoff = work.answer;
        }

        if (route_index + 1 < routes_len) {
            route_index += 1;
            continue;
        }

        if (quota_waits >= native.MAX_QUOTA_WAITS) {
            const raw = first_non_empty(
                work.@"error",
                work.result,
                "all subagent routes exhausted after quota waits",
            );
            const detail = try std.fmt.allocPrint(
                r.arena,
                "review_panel {s} failed: {s}",
                .{ label, raw },
            );
            return .{ .member = .{ .quota_exhausted = .{
                .child_id = work.child_id,
                .detail = detail,
            } } };
        }

        switch (try run_panel_member_quota_sleep(r, member_index, work, quota_waits + 1)) {
            .done => {},
            .sleeping => |until_ms| return .{ .member = .{ .sleeping = until_ms } },
            .failed => |msg| return .{ .failed = msg },
        }
        quota_waits += 1;
        route_index = 0;
    }
    unreachable;
}

fn run_panel_member_attempt(
    r: *Runner,
    member_index: usize,
    label: []const u8,
    tip: []const u8,
    task: []const u8,
    name: []const u8,
    route: ActiveRoute,
    route_index: usize,
    quota_wait: u32,
    handoff: []const u8,
) Allocator.Error!FanMemberOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, FanMemberInput{
        .workflow = @tagName(r.opts.workflow),
        .stage = "review",
        .member_index = member_index,
        .label = label,
        .tip = tip,
        .kind = @tagName(run_module.TaskKind.review),
        .task = task,
        .name = name,
        .model = route.model,
        .effort = route.effort_name(),
        .handoff = handoff,
        .worktree = false,
        .group = r.opts.group,
        .route_index = route_index,
        .quota_wait = quota_wait,
    }, .{});

    const advance = try advance_keyed_step(r, .review, input_json);
    return finish_or_poll_fan_member(
        r,
        advance,
        input_json,
        .review,
        task,
        name,
        route,
        handoff,
    );
}

fn run_panel_member_quota_sleep(
    r: *Runner,
    member_index: usize,
    work: WorkEval,
    quota_wait: u32,
) Allocator.Error!MemberSleepOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, MemberSleepInput{
        .workflow = @tagName(r.opts.workflow),
        .member_index = member_index,
        .child_id = work.child_id,
        .quota_wait = quota_wait,
        .reset_at_ms = work.reset_at_ms,
    }, .{});

    const advance = try advance_keyed_step(r, .sleep, input_json);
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
        (if (reset_ms > created_ms) reset_ms else created_ms + native.DEFAULT_QUOTA_BACKOFF_MS)
    else
        created_ms + native.DEFAULT_QUOTA_BACKOFF_MS;

    if (r.opts.now_ms < until_ms) {
        return .{ .sleeping = until_ms };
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

fn run_fan_member_step(
    r: *Runner,
    verb: journal.Verb,
    stage: []const u8,
    member_index: usize,
    label: []const u8,
    tip: []const u8,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
    route: ActiveRoute,
) Allocator.Error!FanMemberOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, FanMemberInput{
        .workflow = @tagName(r.opts.workflow),
        .stage = stage,
        .member_index = member_index,
        .label = label,
        .tip = tip,
        .kind = @tagName(kind),
        .task = task,
        .name = name,
        .model = route.model,
        .effort = route.effort_name(),
        .worktree = false,
        .group = r.opts.group,
    }, .{});

    const advance = try r.advance_step(verb, input_json);
    return finish_or_poll_fan_member(
        r,
        advance,
        input_json,
        kind,
        task,
        name,
        route,
        "",
    );
}

fn finish_or_poll_fan_member(
    r: *Runner,
    advance: native.StepAdvance,
    input_json: []const u8,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
    route: ActiveRoute,
    handoff: []const u8,
) Allocator.Error!FanMemberOutcome {
    const StepInfo = struct { journal.StepRef, u32, []const u8 };
    const ref, const attempt, const recorded_child = @as(StepInfo, switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done, .failed => {
                const parsed = r.decode_work_record(st.result orelse "{}") catch {
                    return .{ .failed = try r.gpa.dupe(
                        u8,
                        "workflow: invalid journaled fan member record",
                    ) };
                };
                return .{ .slot = .{ .finished = parsed } };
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
    const req_id = std.fmt.bufPrint(&req_buf, "wf.{d}.{d}", .{ ref.n, attempt }) catch unreachable;
    var id_buf: [19]u8 = undefined;
    const derived_id = run_module.request_run_id(&id_buf, r.opts.owner, req_id);

    const child_id: []const u8, const initial_status: ?runtime.ChildStatus =
        if (recorded_child.len > 0)
            .{ recorded_child, null }
        else switch (try ensure_readonly_child_started(
            r,
            ref,
            derived_id,
            req_id,
            input_json,
            kind,
            task,
            name,
            route,
            handoff,
        )) {
            .started => |s| .{ s.child_id, s.status },
            .refused => |eval| return .{ .slot = .{ .finished = eval } },
            .failed => |msg| return .{ .failed = msg },
        };

    const status = initial_status orelse blk: {
        const looked = r.opts.callbacks.lookup_child(
            r.opts.callbacks.ctx,
            r.arena,
            child_id,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow lookup_child failed: {t}", .{err});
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
        return .{ .slot = .{ .live = try r.arena.dupe(u8, child_id) } };
    }

    return switch (try finish_child_step(r, ref, status)) {
        .done => |eval| .{ .slot = .{ .finished = eval } },
        .failed => |msg| .{ .failed = msg },
        .wait => unreachable,
    };
}

fn ensure_readonly_child_started(
    r: *Runner,
    ref: journal.StepRef,
    derived_id: []const u8,
    req_id: []const u8,
    input_json: []const u8,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
    route: ActiveRoute,
    handoff: []const u8,
) Allocator.Error!EnsureChildResult {
    // Crash recovery between `start_child` and `journal_child`: look up the deterministic id first.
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
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_child failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .{ .started = .{ .child_id = st.id, .status = st } };
    }

    const start_res = r.opts.callbacks.start_child(r.opts.callbacks.ctx, r.arena, .{
        .id = derived_id,
        .request_id = req_id,
        .args_json = input_json,
        .task = task,
        .kind = kind,
        .name = name,
        .model = route.model,
        .effort = route.effort,
        .base_branch = "",
        .handoff = handoff,
        .worktree = false,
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

fn finish_child_step(
    r: *Runner,
    ref: journal.StepRef,
    status: runtime.ChildStatus,
) Allocator.Error!WorkStepOutcome {
    const record: WorkRecord = .{
        .child_id = status.id,
        .state = @tagName(status.state),
        .report = @tagName(status.status),
        .result = status.result,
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
        .result = status.result,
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

fn collect_panel_cancel_targets(
    arena: Allocator,
    slots: []const PanelMemberState,
    failed_index: usize,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (slots, 0..) |slot, idx| {
        if (idx == failed_index) continue;
        switch (slot) {
            .live => |id| try out.append(arena, id),
            .sleeping, .finished, .quota_exhausted => {},
        }
    }
    return out.items;
}

fn collect_fan_cancel_targets(
    arena: Allocator,
    policy: native.GroupPolicy,
    slots: []const FanSlotState,
    failed_index: usize,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (slots, 0..) |slot, idx| {
        const should_cancel = switch (policy) {
            .none => false,
            .one_for_all => idx != failed_index,
            .rest_for_one => idx > failed_index,
        };
        if (!should_cancel) continue;
        switch (slot) {
            .live => |id| try out.append(arena, id),
            .finished => {},
        }
    }
    return out.items;
}

fn decode_cancel_plan_record(r: *Runner, raw: []const u8) Allocator.Error!CancelPlanLookup {
    const rec = std.json.parseFromSliceLeaky(
        FanCancelPlanRecord,
        r.arena,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: invalid journaled cancellation plan record",
        ) },
    };
    if (rec.@"error".len > 0) {
        return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
    }
    return .{ .ready = .{
        .failed_index = rec.failed_index,
        .failed_child = rec.failed_child,
        .detail = rec.detail,
        .targets = rec.targets,
    } };
}

fn find_existing_cancel_plan(
    r: *Runner,
    policy: native.GroupPolicy,
) Allocator.Error!CancelPlanLookup {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, FanCancelPlanInput{
        .workflow = @tagName(r.opts.workflow),
        .policy = @tagName(policy),
    }, .{});
    const st = find_keyed_step(r, .decide, input_json) orelse return .none;
    return switch (st.state) {
        .done => decode_cancel_plan_record(r, st.result orelse "{}"),
        .failed => switch (try decode_cancel_plan_record(r, st.result orelse "{}")) {
            .failed => |msg| .{ .failed = msg },
            .ready, .none => .{ .failed = try r.gpa.dupe(
                u8,
                "workflow: cancel plan step failed",
            ) },
        },
        .pending, .running => .none,
    };
}

fn persist_cancel_plan(
    r: *Runner,
    policy: native.GroupPolicy,
    failed_index: usize,
    failed_child: []const u8,
    detail: []const u8,
    targets: []const []const u8,
) Allocator.Error!PersistCancelPlanOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, FanCancelPlanInput{
        .workflow = @tagName(r.opts.workflow),
        .policy = @tagName(policy),
    }, .{});

    const advance = try advance_keyed_step(r, .decide, input_json);
    const ref: journal.StepRef = switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done => switch (try decode_cancel_plan_record(r, st.result orelse "{}")) {
                .ready => |plan| return .{ .ready = plan },
                .failed => |msg| return .{ .failed = msg },
                .none => unreachable,
            },
            .failed => switch (try decode_cancel_plan_record(r, st.result orelse "{}")) {
                .failed => |msg| return .{ .failed = msg },
                .ready, .none => return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: cancel plan step failed",
                ) },
            },
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"error\":\"cancel plan step exceeded max attempts after host restart\"}";
                    journal.journal_end(r.opts.db, step_ref, .{
                        .failed = .{ .cause = .host_restart, .result = fail_json },
                    }, r.opts.now_ms) catch |err| {
                        const msg = try std.fmt.allocPrint(
                            r.gpa,
                            "workflow journal_end failed: {t}",
                            .{err},
                        );
                        return .{ .failed = msg };
                    };
                    return .{ .failed = try r.gpa.dupe(
                        u8,
                        "workflow: cancel plan step exceeded max attempts after host restart",
                    ) };
                }
                _ = journal.journal_retry(r.opts.db, step_ref, r.opts.now_ms) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_retry failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
                break :blk step_ref;
            },
        },
        .created => |created| created,
    };

    const record_json = try std.json.Stringify.valueAlloc(r.arena, FanCancelPlanRecord{
        .failed_index = failed_index,
        .failed_child = failed_child,
        .detail = detail,
        .targets = targets,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
        return .{ .failed = msg };
    };
    return .{ .ready = .{
        .failed_index = failed_index,
        .failed_child = failed_child,
        .detail = detail,
        .targets = targets,
    } };
}

fn cancel_one_member(
    r: *Runner,
    policy: native.GroupPolicy,
    child_id: []const u8,
    reason: []const u8,
) Allocator.Error!?[]u8 {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, FanCancelMemberInput{
        .workflow = @tagName(r.opts.workflow),
        .policy = @tagName(policy),
        .child_id = child_id,
    }, .{});

    const advance = try advance_keyed_step(r, .cleanup, input_json);
    const ref: journal.StepRef = switch (advance) {
        .failed => |msg| return msg,
        .existing => |st| switch (st.state) {
            .done => return null,
            .failed => {
                const rec = std.json.parseFromSliceLeaky(
                    FanCancelMemberRecord,
                    r.arena,
                    st.result orelse "{}",
                    .{ .ignore_unknown_fields = true },
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return try r.gpa.dupe(
                        u8,
                        "workflow: invalid journaled member cancellation record",
                    ),
                };
                const msg = if (rec.@"error".len > 0)
                    rec.@"error"
                else
                    "workflow: cancel member step failed";
                return try r.gpa.dupe(u8, msg);
            },
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"error\":\"cancel step exceeded max attempts after host restart\"}";
                    journal.journal_end(r.opts.db, step_ref, .{
                        .failed = .{ .cause = .host_restart, .result = fail_json },
                    }, r.opts.now_ms) catch |err| {
                        return try std.fmt.allocPrint(
                            r.gpa,
                            "workflow journal_end failed: {t}",
                            .{err},
                        );
                    };
                    return try r.gpa.dupe(
                        u8,
                        "workflow: cancel step exceeded max attempts after host restart",
                    );
                }
                _ = journal.journal_retry(r.opts.db, step_ref, r.opts.now_ms) catch |err| {
                    return try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_retry failed: {t}",
                        .{err},
                    );
                };
                break :blk step_ref;
            },
        },
        .created => |created| created,
    };

    var skipped_terminal = false;
    if (r.opts.callbacks.cancel_child) |cancel_fn| {
        const looked = r.opts.callbacks.lookup_child(
            r.opts.callbacks.ctx,
            r.arena,
            child_id,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.arena,
                "workflow lookup_child failed: {t}",
                .{err},
            );
            return try fail_cancel_member_step(r, ref, child_id, msg);
        };
        if (looked) |status| {
            if (status.state.live()) {
                cancel_fn(r.opts.callbacks.ctx, r.arena, child_id, reason) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.arena,
                        "workflow cancel_child failed: {t}",
                        .{err},
                    );
                    return try fail_cancel_member_step(r, ref, child_id, msg);
                };
            } else {
                skipped_terminal = true;
            }
        } else {
            skipped_terminal = true;
        }
    }

    const record_json = try std.json.Stringify.valueAlloc(r.arena, FanCancelMemberRecord{
        .child_id = child_id,
        .skipped_terminal = skipped_terminal,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        return try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
    };
    return null;
}

fn fail_cancel_member_step(
    r: *Runner,
    ref: journal.StepRef,
    child_id: []const u8,
    msg: []const u8,
) Allocator.Error![]u8 {
    const fail_json = try std.json.Stringify.valueAlloc(r.arena, FanCancelMemberRecord{
        .child_id = child_id,
        .@"error" = msg,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{
        .failed = .{ .cause = .@"error", .result = fail_json },
    }, r.opts.now_ms) catch |jerr| {
        std.log.warn("workflow: journal_end on cancel error failed: {t}", .{jerr});
    };
    return try r.gpa.dupe(u8, msg);
}

fn execute_cancel_plan(
    r: *Runner,
    policy: native.GroupPolicy,
    block_cause: BlockCause,
    plan: CancelPlan,
) Allocator.Error!StepResult {
    const reason = try std.fmt.allocPrint(
        r.arena,
        "{s}: {s} member {d} failed: {s}",
        .{ @tagName(policy), @tagName(r.opts.workflow), plan.failed_index, plan.detail },
    );

    for (plan.targets) |target_id| {
        if (try cancel_one_member(r, policy, target_id, reason)) |err_msg| {
            return .{ .failed = err_msg };
        }
    }
    return blocked_result(r.gpa, block_cause, plan.detail);
}

fn run_fan_cancel_step(
    r: *Runner,
    policy: native.GroupPolicy,
    block_cause: BlockCause,
    failed_index: usize,
    failed_child: []const u8,
    detail: []const u8,
    targets: []const []const u8,
) Allocator.Error!StepResult {
    // Persist the cancel plan in a completed journal step BEFORE invoking any cancel_child call.
    const plan = switch (try persist_cancel_plan(
        r,
        policy,
        failed_index,
        failed_child,
        detail,
        targets,
    )) {
        .ready => |p| p,
        .failed => |msg| return .{ .failed = msg },
    };
    return execute_cancel_plan(r, policy, block_cause, plan);
}

fn run_verifier_step(
    r: *Runner,
    work: WorkEval,
    command: []const u8,
) Allocator.Error!VerifierStepOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, VerifierInput{
        .workflow = @tagName(r.opts.workflow),
        .child_id = work.child_id,
        .command = command,
    }, .{});

    const advance = try r.advance_step(.check, input_json);
    const ref: journal.StepRef = switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done, .failed => return decode_verifier_record(r, st.result orelse "{}"),
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"error\":\"verifier step exceeded max attempts after host restart\"}";
                    journal.journal_end(r.opts.db, step_ref, .{
                        .failed = .{ .cause = .host_restart, .result = fail_json },
                    }, r.opts.now_ms) catch |err| {
                        const msg = try std.fmt.allocPrint(
                            r.gpa,
                            "workflow journal_end failed: {t}",
                            .{err},
                        );
                        return .{ .failed = msg };
                    };
                    return .{ .failed = try r.gpa.dupe(
                        u8,
                        "workflow: verifier step exceeded max attempts after host restart",
                    ) };
                }
                _ = journal.journal_retry(r.opts.db, step_ref, r.opts.now_ms) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_retry failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
                break :blk step_ref;
            },
        },
        .created => |created| created,
    };

    const tree_ctx = r.opts.callbacks.effective_tree_ctx();
    const verify_fn = r.opts.callbacks.run_verifier orelse {
        return finish_verifier_missing(r, ref, command);
    };
    const result = verify_fn(tree_ctx, r.arena, .{
        .command = command,
        .child_id = work.child_id,
        .branch = work.branch,
        .head = work.head,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(
            r.arena,
            "workflow run_verifier failed: {t}",
            .{err},
        );
        return fail_verifier_step(r, ref, msg);
    };

    const record_json = try std.json.Stringify.valueAlloc(r.arena, VerifierRecord{
        .status = @tagName(VerifierRecordStatus.ran),
        .command = command,
        .exit_code = result.exit_code,
        .tail = result.tail,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
        return .{ .failed = msg };
    };
    return .{ .ran = .{
        .command = command,
        .exit_code = result.exit_code,
        .tail = result.tail,
    } };
}

fn finish_verifier_missing(
    r: *Runner,
    ref: journal.StepRef,
    command: []const u8,
) Allocator.Error!VerifierStepOutcome {
    const detail = "no verifier callback configured";
    const record_json = try std.json.Stringify.valueAlloc(r.arena, VerifierRecord{
        .status = @tagName(VerifierRecordStatus.missing_config),
        .command = command,
        .detail = detail,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
        return .{ .failed = msg };
    };
    return .{ .blocked = .{ .blocked = .{
        .cause = .invalid_config,
        .detail = try r.gpa.dupe(u8, detail),
    } } };
}

fn fail_verifier_step(
    r: *Runner,
    ref: journal.StepRef,
    msg: []const u8,
) Allocator.Error!VerifierStepOutcome {
    const fail_json = try std.json.Stringify.valueAlloc(r.arena, VerifierRecord{
        .@"error" = msg,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{
        .failed = .{ .cause = .@"error", .result = fail_json },
    }, r.opts.now_ms) catch |err| {
        std.log.warn("workflow: journal_end on verifier error failed: {t}", .{err});
    };
    return .{ .failed = try r.gpa.dupe(u8, msg) };
}

fn decode_verifier_record(r: *Runner, raw: []const u8) Allocator.Error!VerifierStepOutcome {
    const rec = std.json.parseFromSliceLeaky(
        VerifierRecord,
        r.arena,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: invalid journaled verifier record",
        ) },
    };
    if (rec.@"error".len > 0) {
        return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
    }
    const status = std.meta.stringToEnum(VerifierRecordStatus, rec.status) orelse {
        return .{ .failed = try r.gpa.dupe(u8, "workflow: unknown verifier record status") };
    };
    return switch (status) {
        .ran => .{ .ran = .{
            .command = rec.command,
            .exit_code = rec.exit_code,
            .tail = rec.tail,
        } },
        .missing_config => .{ .blocked = .{ .blocked = .{
            .cause = .invalid_config,
            .detail = try r.gpa.dupe(
                u8,
                if (rec.detail.len > 0) rec.detail else "no verifier callback configured",
            ),
        } } },
    };
}
