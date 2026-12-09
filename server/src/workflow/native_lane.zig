//! Native Zig `lane` workflow implementation on `workflow_step`.
//!
//! Transitions:
//!   work (exec route + S4 WIP fallback + drift/turn-budget steer)
//!   -> accept (clean non-main worktree)
//!   -> check (project checks; failures consume rework budget)
//!   -> prove (typed red/green verdict; `fix` requires verified pair)
//!   -> classify (typed diff risk reasons; non-risky non-design skips review -> ready)
//!   -> review (read-only reviewer on `think` route with S4 route fallback)
//!   -> judge (`approve` -> ready; `changes` consumes rework budget; else blocked)

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_module = @import("../subagent/run.zig");
const strategy = @import("../subagent/strategy.zig");
const journal = @import("journal.zig");
const native = @import("native.zig");
const native_integrate = @import("native_integrate.zig");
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

pub const RouteList = struct {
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

/// Policy parameters allowing `lane`, `design`, and `docs` to share one durable lane engine.
pub const LanePolicy = struct {
    default_work_role: strategy.RouteRole = .exec,
    effective_kind: ?run_module.TaskKind = null,
    require_red_green: bool = true,
    always_review: bool = false,
    surface_open_decisions: bool = false,
    /// `lane_merge`: with `Options.publish_delegated`, continue from `ready` into the
    /// integration part for the lane tip.
    publish_after_ready: bool = false,
};

fn resolve_work_routes(opts: native.Options, default_role: strategy.RouteRole) RouteList {
    const role = opts.route_role orelse default_role;
    const from_table = opts.route_table.get(role);
    const fallback: ActiveRoute = .{ .model = opts.model, .effort = opts.effort };
    if (from_table.len > 0) {
        return .{ .entries = from_table, .fallback = fallback };
    }
    if (opts.subagent_routes.len > 0) {
        return .{ .entries = opts.subagent_routes, .fallback = fallback };
    }
    return .{ .entries = &.{}, .fallback = fallback };
}

fn resolve_review_routes(opts: native.Options) RouteList {
    const fallback: ActiveRoute = .{ .model = opts.model, .effort = opts.effort };
    const from_table = opts.route_table.get(.think);
    if (from_table.len > 0) {
        return .{ .entries = from_table, .fallback = fallback };
    }
    return .{ .entries = &.{}, .fallback = .{ .model = opts.model, .effort = opts.effort } };
}

const LaneWorkInput = struct {
    workflow: []const u8 = "lane",
    stage: []const u8,
    cycle: u32,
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

const ReworkReason = enum {
    subagent_issues,
    check_failed,
    missing_red_green,
    review_changes_requested,
};

const ReworkInput = struct {
    workflow: []const u8 = "lane",
    stage: []const u8 = "rework",
    rework_num: u32,
    child_id: []const u8,
    reason: []const u8,
    message: []const u8,
};

const SteerInput = struct {
    lane_steer: bool = true,
    workflow: []const u8 = "lane",
    work_step: u32,
    steer_kind: []const u8,
    child_id: []const u8,
};

const LaneCheckInput = struct {
    workflow: []const u8 = "lane",
    stage: []const u8 = "check",
    cycle: u32,
    child_id: []const u8,
    branch: []const u8,
    head: []const u8,
};

const LaneCheckStatus = enum {
    passed,
    check_failed,
    blocked,
};

const LaneCheckRecord = struct {
    status: []const u8 = "",
    cause: []const u8 = "",
    branch: []const u8 = "",
    dirty: bool = false,
    exit_code: i32 = 0,
    detail: []const u8 = "",
};

const LaneCheckOutcome = union(enum) {
    passed: []const u8,
    check_failed: []const u8,
    blocked: Outcome,
    failed: []u8,
};

const LaneProveInput = struct {
    workflow: []const u8 = "lane",
    stage: []const u8 = "prove",
    cycle: u32,
    kind: []const u8,
    child_id: []const u8,
    branch: []const u8,
    head: []const u8,
};

const LaneProveStatus = enum {
    verified,
    missing,
};

const LaneProveRecord = struct {
    status: []const u8 = "",
    detail: []const u8 = "",
};

const LaneProveOutcome = union(enum) {
    verified: void,
    missing: []const u8,
    failed: []u8,
};

const LaneClassifyInput = struct {
    workflow: []const u8 = "lane",
    stage: []const u8 = "classify",
    cycle: u32,
    kind: []const u8,
    child_id: []const u8,
    branch: []const u8,
    head: []const u8,
};

const LaneClassifyRecord = struct {
    needs_review: bool = false,
    reasons: []const []const u8 = &.{},
};

const LaneClassifyOutcome = union(enum) {
    done: struct {
        needs_review: bool,
        reasons: []const []const u8,
    },
    failed: []u8,
};

const SteerResult = union(enum) {
    ok: void,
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

/// Executes one replay pass of the native `lane` workflow against `workflow_step`.
pub fn run(r: *Runner) Allocator.Error!StepResult {
    return run_with_policy(r, .{});
}

/// Executes one replay pass of a lane-backed workflow (`lane`, `design`, or `docs`).
pub fn run_with_policy(r: *Runner, policy: LanePolicy) Allocator.Error!StepResult {
    const effective_kind = policy.effective_kind orelse r.opts.kind;
    const work_routes = resolve_work_routes(r.opts, policy.default_work_role);
    var current_work = switch (try run_work_loop(
        r,
        work_routes,
        .work,
        0,
        effective_kind,
        r.opts.task,
        r.opts.name,
        true,
        "",
        "",
        true,
    )) {
        .done => |w| w,
        .blocked => |b| return .{ .done = b },
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };

    var rework_used: u32 = 0;
    const rework_max = r.opts.rework_max;

    while (rework_used <= rework_max) {
        // 1. Accept subagent terminal state and report status.
        if (current_work.refused.len > 0) {
            return blocked_result(r.gpa, .refused, current_work.refused);
        }
        switch (current_work.state) {
            .done => {},
            .failed, .cancelled, .died, .queued, .running, .sleeping => {
                const detail = first_non_empty(
                    current_work.@"error",
                    current_work.result,
                    @tagName(current_work.state),
                );
                return blocked_result(r.gpa, .subagent_failed, detail);
            },
        }

        switch (current_work.report) {
            .pass => {},
            .issues => {
                const detail = first_non_empty(
                    current_work.result,
                    current_work.@"error",
                    "subagent reported issues",
                );
                if (can_rework(r, rework_used, rework_max)) {
                    rework_used += 1;
                    const msg = try std.fmt.allocPrint(
                        r.arena,
                        "Rework required (attempt {d}/{d}): previous attempt reported issues: {s}",
                        .{ rework_used, rework_max, detail },
                    );
                    current_work = switch (try run_rework_cycle(
                        r,
                        work_routes,
                        current_work.child_id,
                        rework_used,
                        .subagent_issues,
                        msg,
                    )) {
                        .done => |w| w,
                        .blocked => |b| return .{ .done = b },
                        .wait => |w| return .{ .wait = w },
                        .failed => |err_msg| return .{ .failed = err_msg },
                    };
                    continue;
                }
                const cause: BlockCause = if (rework_used > 0)
                    .rework_exhausted
                else
                    .subagent_issues;
                return blocked_result(r.gpa, cause, detail);
            },
            .blocked, .none => {
                const detail = first_non_empty(
                    current_work.result,
                    current_work.@"error",
                    @tagName(current_work.report),
                );
                return blocked_result(r.gpa, .subagent_issues, detail);
            },
        }

        // 2. Accept clean non-main worktree and run project checks.
        const checked_branch = switch (try run_lane_check_step(r, current_work, rework_used)) {
            .passed => |branch| branch,
            .blocked => |outcome| return .{ .done = outcome },
            .failed => |msg| return .{ .failed = msg },
            .check_failed => |detail| {
                if (can_rework(r, rework_used, rework_max)) {
                    rework_used += 1;
                    const msg = try std.fmt.allocPrint(
                        r.arena,
                        "Rework required (attempt {d}/{d}): project checks failed: {s}",
                        .{ rework_used, rework_max, detail },
                    );
                    current_work = switch (try run_rework_cycle(
                        r,
                        work_routes,
                        current_work.child_id,
                        rework_used,
                        .check_failed,
                        msg,
                    )) {
                        .done => |w| w,
                        .blocked => |b| return .{ .done = b },
                        .wait => |w| return .{ .wait = w },
                        .failed => |err_msg| return .{ .failed = err_msg },
                    };
                    continue;
                }
                return blocked_result(r.gpa, .check_failed, detail);
            },
        };

        // 3. Prove: verify typed red/green evidence when required by policy.
        if (policy.require_red_green) {
            switch (try run_lane_prove_step(
                r,
                effective_kind,
                current_work,
                checked_branch,
                rework_used,
            )) {
                .verified => {},
                .failed => |msg| return .{ .failed = msg },
                .missing => |detail| {
                    if (can_rework(r, rework_used, rework_max)) {
                        rework_used += 1;
                        const msg = try std.fmt.allocPrint(
                            r.arena,
                            "Rework required (attempt {d}/{d}): missing red/green proof: {s}",
                            .{ rework_used, rework_max, detail },
                        );
                        current_work = switch (try run_rework_cycle(
                            r,
                            work_routes,
                            current_work.child_id,
                            rework_used,
                            .missing_red_green,
                            msg,
                        )) {
                            .done => |w| w,
                            .blocked => |b| return .{ .done = b },
                            .wait => |w| return .{ .wait = w },
                            .failed => |err_msg| return .{ .failed = err_msg },
                        };
                        continue;
                    }
                    return blocked_result(r.gpa, .missing_red_green, detail);
                },
            }
        }

        // 4. Classify risk at tip T; non-risky non-design diffs skip review.
        const classified = switch (try run_lane_classify_step(
            r,
            effective_kind,
            policy.always_review,
            current_work,
            checked_branch,
            rework_used,
        )) {
            .done => |c| c,
            .failed => |msg| return .{ .failed = msg },
        };

        if (!classified.needs_review) {
            return finish_ready_with_policy(r, policy, current_work, checked_branch, rework_used);
        }

        // 5. Review: start read-only reviewer on `think` route with S4 fallback.
        const review_routes = resolve_review_routes(r.opts);
        const review_task = try build_review_task(
            r.arena,
            current_work,
            checked_branch,
            classified.reasons,
        );
        const review_work = switch (try run_work_loop(
            r,
            review_routes,
            .review,
            rework_used,
            .review,
            review_task,
            "review",
            false,
            "",
            "",
            false,
        )) {
            .done => |w| w,
            .blocked => |b| return .{ .done = b },
            .wait => |w| return .{ .wait = w },
            .failed => |msg| return .{ .failed = msg },
        };

        // 6. Judge typed review verdict.
        if (review_work.refused.len > 0) {
            return blocked_result(r.gpa, .review_failed, review_work.refused);
        }
        switch (review_work.state) {
            .done => {},
            .failed, .cancelled, .died, .queued, .running, .sleeping => {
                const detail = first_non_empty(
                    review_work.@"error",
                    review_work.result,
                    @tagName(review_work.state),
                );
                return blocked_result(r.gpa, .review_failed, detail);
            },
        }

        const verdict = review_work.verdict orelse {
            return blocked_result(r.gpa, .review_failed, "reviewer did not return a typed verdict");
        };
        switch (verdict) {
            .approve => return finish_ready_with_policy(
                r,
                policy,
                current_work,
                checked_branch,
                rework_used,
            ),
            .changes => {
                const detail = first_non_empty(
                    review_work.result,
                    review_work.answer,
                    "reviewer requested changes",
                );
                if (can_rework(r, rework_used, rework_max)) {
                    rework_used += 1;
                    const msg = try std.fmt.allocPrint(
                        r.arena,
                        "Rework required (attempt {d}/{d}): reviewer requested changes: {s}",
                        .{ rework_used, rework_max, detail },
                    );
                    current_work = switch (try run_rework_cycle(
                        r,
                        work_routes,
                        current_work.child_id,
                        rework_used,
                        .review_changes_requested,
                        msg,
                    )) {
                        .done => |w| w,
                        .blocked => |b| return .{ .done = b },
                        .wait => |w| return .{ .wait = w },
                        .failed => |err_msg| return .{ .failed = err_msg },
                    };
                    continue;
                }
                return blocked_result(r.gpa, .review_changes_requested, detail);
            },
        }
    }
    unreachable;
}

fn can_rework(r: *const Runner, rework_used: u32, rework_max: u32) bool {
    return rework_used < rework_max and r.opts.callbacks.resume_child != null;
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

fn finish_ready_with_policy(
    r: *Runner,
    policy: LanePolicy,
    work: WorkEval,
    checked_branch: []const u8,
    cycle: u32,
) Allocator.Error!StepResult {
    if (policy.publish_after_ready and r.opts.publish_delegated) {
        return native_integrate.publish_lane_tip(r, work, checked_branch);
    }
    if (!policy.surface_open_decisions) {
        return finish_ready(r.gpa, work, &.{});
    }
    const decisions = switch (try run_open_decisions_step(r, work, checked_branch, cycle)) {
        .done => |list| list,
        .failed => |msg| return .{ .failed = msg },
    };
    return finish_ready(r.gpa, work, decisions);
}

fn finish_ready(
    gpa: Allocator,
    work: WorkEval,
    open_decisions: []const []const u8,
) Allocator.Error!StepResult {
    const base = if (work.head.len > 0 and work.result.len > 0)
        try std.fmt.allocPrint(gpa, "ready at {s}: {s}", .{ work.head, work.result })
    else if (work.head.len > 0)
        try std.fmt.allocPrint(gpa, "ready at {s}", .{work.head})
    else if (work.result.len > 0)
        try std.fmt.allocPrint(gpa, "ready: {s}", .{work.result})
    else
        try gpa.dupe(u8, "ready");
    if (open_decisions.len == 0) {
        return .{ .done = .{ .passed = base } };
    }
    defer gpa.free(base);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "\nopen user decisions:");
    for (open_decisions) |decision| {
        try out.appendSlice(gpa, "\n- ");
        try out.appendSlice(gpa, decision);
    }
    return .{ .done = .{ .passed = try out.toOwnedSlice(gpa) } };
}

fn build_review_task(
    arena: Allocator,
    work: WorkEval,
    branch: []const u8,
    reasons: []const []const u8,
) Allocator.Error![]const u8 {
    const joined = if (reasons.len > 0)
        try std.mem.join(arena, "; ", reasons)
    else
        "design review";
    const tip = if (work.head.len > 0) work.head else "HEAD";
    return std.fmt.allocPrint(
        arena,
        "Review branch {s} at tip {s} (risk: {s}). Subagent summary: {s}",
        .{
            if (branch.len > 0) branch else work.branch,
            tip,
            joined,
            if (work.result.len > 0) work.result else "none",
        },
    );
}

pub const WorkStageKind = enum {
    work,
    review,
    /// One `fix` lane started by `integrate` or `lane_merge` on a red gate.
    gate_fix,
};

pub fn run_work_loop(
    r: *Runner,
    routes: RouteList,
    stage: WorkStageKind,
    cycle: u32,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
    worktree: bool,
    initial_base_branch: []const u8,
    initial_handoff: []const u8,
    enable_steer: bool,
) Allocator.Error!WorkLoopOutcome {
    const routes_len = routes.count();
    assert(routes_len > 0);
    const max_iterations = routes_len * (native.MAX_QUOTA_WAITS + 1);

    var route_index: usize = 0;
    var quota_waits: u32 = 0;
    var base_branch = initial_base_branch;
    var handoff = initial_handoff;

    var iteration: usize = 0;
    while (iteration < max_iterations) : (iteration += 1) {
        const route = routes.at(route_index);
        const work = switch (try run_child_step(
            r,
            stage,
            cycle,
            kind,
            task,
            name,
            worktree,
            route,
            route_index,
            quota_waits,
            base_branch,
            handoff,
            enable_steer,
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

        if (worktree) {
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

fn run_child_step(
    r: *Runner,
    stage: WorkStageKind,
    cycle: u32,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
    worktree: bool,
    route: ActiveRoute,
    route_index: usize,
    quota_wait: u32,
    base_branch: []const u8,
    handoff: []const u8,
    enable_steer: bool,
) Allocator.Error!WorkStepOutcome {
    const verb = switch (stage) {
        .work, .gate_fix => native.verb_for_kind(kind),
        .review => journal.Verb.review,
    };
    const input_json = try std.json.Stringify.valueAlloc(r.arena, LaneWorkInput{
        .workflow = @tagName(r.opts.workflow),
        .stage = @tagName(stage),
        .cycle = cycle,
        .kind = @tagName(kind),
        .task = task,
        .name = name,
        .model = route.model,
        .effort = route.effort_name(),
        .base_branch = base_branch,
        .handoff = handoff,
        .worktree = worktree,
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
                        "workflow: invalid journaled lane work step record",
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
        else switch (try ensure_child_started(
            r,
            ref,
            derived_id,
            req_id,
            input_json,
            kind,
            task,
            name,
            worktree,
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
        if (enable_steer) {
            switch (try maybe_send_steers(r, ref.n, child_id, status)) {
                .ok => {},
                .failed => |msg| return .{ .failed = msg },
            }
        }
        return .{ .wait = .{
            .kind = .subagent,
            .arg = try r.gpa.dupe(u8, child_id),
            .until_ms = 0,
        } };
    }

    return finish_child_step(r, ref, status);
}

fn ensure_child_started(
    r: *Runner,
    ref: journal.StepRef,
    derived_id: []const u8,
    req_id: []const u8,
    input_json: []const u8,
    kind: run_module.TaskKind,
    task: []const u8,
    name: []const u8,
    worktree: bool,
    route: ActiveRoute,
    base_branch: []const u8,
    handoff: []const u8,
) Allocator.Error!EnsureChildResult {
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
        .base_branch = base_branch,
        .handoff = handoff,
        .worktree = worktree,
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
                .verdict = null,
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

fn run_rework_cycle(
    r: *Runner,
    work_routes: RouteList,
    child_id: []const u8,
    rework_num: u32,
    reason: ReworkReason,
    message: []const u8,
) Allocator.Error!WorkLoopOutcome {
    const reworked = switch (try run_rework_step(r, child_id, rework_num, reason, message)) {
        .done => |w| w,
        .wait => |w| return .{ .wait = w },
        .failed => |msg| return .{ .failed = msg },
    };

    if (reworked.refused.len > 0 or
        !native.fallback_for_cause(reworked.end_cause, reworked.content_flagged))
    {
        return .{ .done = reworked };
    }

    // If the resumed run hits a route-fallback cause, commit WIP and start a new run on the
    // configured route list rather than attempting a cross-provider resume.
    const wip = switch (try r.run_wip_commit_step(reworked, 0, rework_num)) {
        .ok => |saved| saved,
        .blocked => |outcome| return .{ .blocked = outcome },
        .failed => |msg| return .{ .failed = msg },
    };
    const base_branch = if (wip.branch.len > 0) wip.branch else reworked.branch;
    const handoff = if (reworked.answer.len > 0) reworked.answer else message;
    return run_work_loop(
        r,
        work_routes,
        .work,
        rework_num,
        r.opts.kind,
        r.opts.task,
        r.opts.name,
        true,
        base_branch,
        handoff,
        true,
    );
}

fn run_rework_step(
    r: *Runner,
    child_id: []const u8,
    rework_num: u32,
    reason: ReworkReason,
    message: []const u8,
) Allocator.Error!WorkStepOutcome {
    assert(child_id.len > 0);
    const input_json = try std.json.Stringify.valueAlloc(r.arena, ReworkInput{
        .workflow = @tagName(r.opts.workflow),
        .rework_num = rework_num,
        .child_id = child_id,
        .reason = @tagName(reason),
        .message = message,
    }, .{});

    const advance = try r.advance_step(.rework, input_json);
    const ReworkStepInfo = struct { journal.StepRef, u32, []const u8, bool };
    const ref, const attempt, const recorded_child, const is_existing =
        @as(ReworkStepInfo, switch (advance) {
            .failed => |msg| return .{ .failed = msg },
            .existing => |st| switch (st.state) {
                .done, .failed => {
                    const parsed = r.decode_work_record(st.result orelse "{}") catch {
                        return .{ .failed = try r.gpa.dupe(
                            u8,
                            "workflow: invalid journaled rework step record",
                        ) };
                    };
                    return .{ .done = parsed };
                },
                .pending, .running => .{
                    .{ .run = r.opts.owner, .n = st.n },
                    st.attempt,
                    st.child,
                    true,
                },
            },
            .created => |created| .{ created, 1, "", false },
        });

    var effective_attempt = attempt;
    var active_child = recorded_child;
    var initial_status: ?runtime.ChildStatus = null;

    if (active_child.len == 0) {
        if (is_existing) {
            // Crash recovery between `resume_child` and `journal_child`: if the same run is
            // already live, bind it without calling `resume_child` a second time.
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
            if (looked) |st| {
                if (st.state.live()) {
                    journal.journal_child(r.opts.db, ref, st.id) catch |err| {
                        const msg = try std.fmt.allocPrint(
                            r.gpa,
                            "workflow journal_child failed: {t}",
                            .{err},
                        );
                        return .{ .failed = msg };
                    };
                    active_child = st.id;
                    initial_status = st;
                }
            }
        }

        if (active_child.len == 0) {
            if (is_existing) {
                if (effective_attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"ok\":false,\"error\":" ++
                        "\"rework step exceeded max attempts after host restart\"}";
                    journal.journal_end(r.opts.db, ref, .{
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
                        "workflow: rework step exceeded max attempts after host restart",
                    ) };
                }
                effective_attempt = journal.journal_retry(
                    r.opts.db,
                    ref,
                    r.opts.now_ms,
                ) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_retry failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
            }

            const resume_fn = r.opts.callbacks.resume_child orelse {
                return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: resume_child callback is required for rework",
                ) };
            };
            var key_buf: [64]u8 = undefined;
            const step_key = std.fmt.bufPrint(
                &key_buf,
                "wf.rework.{d}.{d}",
                .{ ref.n, effective_attempt },
            ) catch unreachable;
            const resume_res = resume_fn(r.opts.callbacks.ctx, r.arena, .{
                .id = child_id,
                .message = message,
                .step_key = step_key,
            }) catch |err| {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow resume_child failed: {t}",
                    .{err},
                );
                return .{ .failed = msg };
            };
            switch (resume_res) {
                .ok => |resumed_id| {
                    if (!std.mem.eql(u8, resumed_id, child_id)) {
                        const msg = try std.fmt.allocPrint(
                            r.gpa,
                            "workflow: resume_child must resume the same run {s}, got {s}",
                            .{ child_id, resumed_id },
                        );
                        return .{ .failed = msg };
                    }
                    journal.journal_child(r.opts.db, ref, resumed_id) catch |err| {
                        const msg = try std.fmt.allocPrint(
                            r.gpa,
                            "workflow journal_child failed: {t}",
                            .{err},
                        );
                        return .{ .failed = msg };
                    };
                    active_child = resumed_id;
                },
                .refused => |why| {
                    const record_json = try std.json.Stringify.valueAlloc(r.arena, WorkRecord{
                        .child_id = child_id,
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
                    return .{ .done = .{
                        .child_id = child_id,
                        .state = .failed,
                        .report = .none,
                        .result = "",
                        .@"error" = "",
                        .branch = "",
                        .head = "",
                        .verdict = null,
                        .refused = why,
                        .end_cause = .none,
                        .content_flagged = false,
                        .reset_at_ms = null,
                        .answer = "",
                    } };
                },
            }
        }
    }

    const status = initial_status orelse blk: {
        const looked = r.opts.callbacks.lookup_child(
            r.opts.callbacks.ctx,
            r.arena,
            active_child,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow lookup_child failed: {t}", .{err});
            return .{ .failed = msg };
        };
        break :blk looked orelse {
            const msg = try std.fmt.allocPrint(
                r.gpa,
                "workflow: child run {s} was not found",
                .{active_child},
            );
            return .{ .failed = msg };
        };
    };

    if (status.state.live()) {
        switch (try maybe_send_steers(r, ref.n, active_child, status)) {
            .ok => {},
            .failed => |msg| return .{ .failed = msg },
        }
        return .{ .wait = .{
            .kind = .subagent,
            .arg = try r.gpa.dupe(u8, active_child),
            .until_ms = 0,
        } };
    }

    return finish_child_step(r, ref, status);
}

fn maybe_send_steers(
    r: *Runner,
    work_step_n: u32,
    child_id: []const u8,
    status: runtime.ChildStatus,
) Allocator.Error!SteerResult {
    switch (native.DriftLevel.from_status(status.drift, status.drift_level)) {
        .none => {},
        .level_1 => {
            switch (try ensure_steer_sent(r, work_step_n, child_id, .drift_level_1, status)) {
                .ok => {},
                .failed => |msg| return .{ .failed = msg },
            }
        },
        .level_2 => {
            // Level 2 parent notice is sent at most once for the subagent run.
            switch (try ensure_steer_sent(r, 0, child_id, .drift_level_2, status)) {
                .ok => {},
                .failed => |msg| return .{ .failed = msg },
            }
        },
    }

    if (native.should_warn_turn_budget(status.turn_count, r.opts.turn_budget)) {
        switch (try ensure_steer_sent(r, work_step_n, child_id, .turn_budget, status)) {
            .ok => {},
            .failed => |msg| return .{ .failed = msg },
        }
    }
    return .ok;
}

fn ensure_steer_sent(
    r: *Runner,
    work_step_key: u32,
    child_id: []const u8,
    kind: native.SteerKind,
    status: runtime.ChildStatus,
) Allocator.Error!SteerResult {
    const send_fn = r.opts.callbacks.send_steer orelse return .ok;

    const input_json = try std.json.Stringify.valueAlloc(r.arena, SteerInput{
        .workflow = @tagName(r.opts.workflow),
        .work_step = work_step_key,
        .steer_kind = @tagName(kind),
        .child_id = child_id,
    }, .{});
    var hash_buf: [16]u8 = undefined;
    const args_hash = journal.hash_args(input_json, &hash_buf);

    var existing_step: ?journal.Step = null;
    for (r.steps) |st| {
        if (st.verb == .decide and std.mem.eql(u8, st.args_hash, args_hash)) {
            existing_step = st;
            break;
        }
    }

    const ref: journal.StepRef = if (existing_step) |st| switch (st.state) {
        .done => return .ok,
        .failed => return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: prior steer step failed in journal",
        ) },
        .pending, .running => blk: {
            const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
            if (st.attempt >= runtime.MAX_ATTEMPTS) {
                const fail_json =
                    "{\"ok\":false,\"error\":" ++
                    "\"steer step exceeded max attempts after host restart\"}";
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
                    "workflow: steer step exceeded max attempts after host restart",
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
    } else journal.journal_begin(
        r.opts.db,
        r.opts.owner,
        .decide,
        input_json,
        r.opts.now_ms,
    ) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_begin failed: {t}", .{err});
        return .{ .failed = msg };
    };

    const steer_msg = try format_steer_message(r, child_id, kind, status);
    send_fn(r.opts.callbacks.ctx, r.arena, steer_msg) catch |err| {
        const msg = try std.fmt.allocPrint(r.arena, "workflow send_steer failed: {t}", .{err});
        const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
            .ok = false,
            .@"error" = msg,
        }, .{});
        journal.journal_end(r.opts.db, ref, .{
            .failed = .{ .cause = .@"error", .result = fail_json },
        }, r.opts.now_ms) catch |jerr| {
            std.log.warn("workflow: journal_end on steer error failed: {t}", .{jerr});
        };
        return .{ .failed = try r.gpa.dupe(u8, msg) };
    };

    const done_json = try std.json.Stringify.valueAlloc(r.arena, .{
        .ok = true,
        .recipient = @tagName(steer_msg.recipient),
        .kind = @tagName(steer_msg.kind),
        .target_run = steer_msg.target_run,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = done_json }, r.opts.now_ms) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
        return .{ .failed = msg };
    };
    return .ok;
}

fn format_steer_message(
    r: *Runner,
    child_id: []const u8,
    kind: native.SteerKind,
    status: runtime.ChildStatus,
) Allocator.Error!native.SteerMessage {
    return switch (kind) {
        .drift_level_1 => .{
            .recipient = .subagent,
            .kind = .drift_level_1,
            .target_run = child_id,
            .subagent_run = child_id,
            .text = if (status.drift_text.len > 0)
                try std.fmt.allocPrint(
                    r.arena,
                    "Focus check ({s}): {s} Return to the assigned brief, " ++
                        "finish the smallest complete change, and verify.",
                    .{ @tagName(status.drift), status.drift_text },
                )
            else
                try std.fmt.allocPrint(
                    r.arena,
                    "Focus check ({s}): return to the assigned brief, " ++
                        "finish the smallest complete change, and verify.",
                    .{@tagName(status.drift)},
                ),
        },
        .drift_level_2 => .{
            .recipient = .parent,
            .kind = .drift_level_2,
            .target_run = if (r.opts.parent.len > 0) r.opts.parent else r.opts.owner,
            .subagent_run = child_id,
            .text = if (status.drift_text.len > 0)
                try std.fmt.allocPrint(
                    r.arena,
                    "[ymir focus] subagent {s} drifts ({s}, level 2): {s}",
                    .{ child_id, @tagName(status.drift), status.drift_text },
                )
            else
                try std.fmt.allocPrint(
                    r.arena,
                    "[ymir focus] subagent {s} drifts ({s}, level 2).",
                    .{ child_id, @tagName(status.drift) },
                ),
        },
        .turn_budget => .{
            .recipient = .subagent,
            .kind = .turn_budget,
            .target_run = child_id,
            .subagent_run = child_id,
            .text = try std.fmt.allocPrint(
                r.arena,
                "Turn budget warning: {d} of {d} turns used. " ++
                    "Wrap up edits, run verification, and report.",
                .{ status.turn_count, r.opts.turn_budget },
            ),
        },
    };
}

fn run_lane_check_step(
    r: *Runner,
    work: WorkEval,
    cycle: u32,
) Allocator.Error!LaneCheckOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, LaneCheckInput{
        .workflow = @tagName(r.opts.workflow),
        .cycle = cycle,
        .child_id = work.child_id,
        .branch = work.branch,
        .head = work.head,
    }, .{});

    const advance = try r.advance_step(.check, input_json);
    const ref: journal.StepRef = switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done, .failed => return decode_lane_check_record(r, st.result orelse "{}"),
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"status\":\"blocked\",\"cause\":\"check_failed\"," ++
                        "\"detail\":\"check step exceeded max attempts after host restart\"}";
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
                        "workflow: check step exceeded max attempts after host restart",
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

    const inspect_fn = r.opts.callbacks.inspect_tree orelse {
        return fail_lane_step(r, ref, "workflow: inspect_tree callback is required");
    };
    const target: native.CheckTarget = .{
        .child_id = work.child_id,
        .branch = work.branch,
        .head = work.head,
    };
    const tree_ctx = r.opts.callbacks.effective_tree_ctx();
    const tree = inspect_fn(tree_ctx, r.arena, target) catch |err| {
        const msg = try std.fmt.allocPrint(r.arena, "workflow inspect_tree failed: {t}", .{err});
        return fail_lane_step(r, ref, msg);
    };

    if (tree.dirty) {
        return finish_lane_check_blocked(
            r,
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
        return finish_lane_check_blocked(r, ref, tree, .main_branch, 0, detail);
    }

    const check_res: native.CheckResult = if (r.opts.callbacks.run_check) |check_fn|
        check_fn(tree_ctx, r.arena, target) catch |err| {
            const msg = try std.fmt.allocPrint(r.arena, "workflow run_check failed: {t}", .{err});
            return fail_lane_step(r, ref, msg);
        }
    else
        .missing_config;

    return switch (check_res) {
        .missing_config => finish_lane_check_blocked(
            r,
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
                try std.fmt.allocPrint(r.arena, "check failed with exit code {d}", .{f.exit_code});
            const record_json = try std.json.Stringify.valueAlloc(r.arena, LaneCheckRecord{
                .status = @tagName(LaneCheckStatus.check_failed),
                .cause = @tagName(BlockCause.check_failed),
                .branch = tree.branch,
                .dirty = false,
                .exit_code = f.exit_code,
                .detail = detail,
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
            break :blk .{ .check_failed = detail };
        },
        .passed => blk: {
            const record_json = try std.json.Stringify.valueAlloc(r.arena, LaneCheckRecord{
                .status = @tagName(LaneCheckStatus.passed),
                .branch = tree.branch,
                .dirty = false,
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
            break :blk .{ .passed = tree.branch };
        },
    };
}

fn finish_lane_check_blocked(
    r: *Runner,
    ref: journal.StepRef,
    tree: native.TreeState,
    cause: BlockCause,
    exit_code: i32,
    detail: []const u8,
) Allocator.Error!LaneCheckOutcome {
    const record_json = try std.json.Stringify.valueAlloc(r.arena, LaneCheckRecord{
        .status = @tagName(LaneCheckStatus.blocked),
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
    return .{ .blocked = .{ .blocked = .{
        .cause = cause,
        .detail = try r.gpa.dupe(u8, detail),
    } } };
}

fn fail_lane_step(
    r: *Runner,
    ref: journal.StepRef,
    message: []const u8,
) Allocator.Error!LaneCheckOutcome {
    const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
        .ok = false,
        .@"error" = message,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{
        .failed = .{ .cause = .@"error", .result = fail_json },
    }, r.opts.now_ms) catch |err| {
        std.log.warn("workflow: journal_end on lane check error failed: {t}", .{err});
    };
    return .{ .failed = try r.gpa.dupe(u8, message) };
}

fn decode_lane_check_record(r: *Runner, raw: []const u8) Allocator.Error!LaneCheckOutcome {
    const Wire = struct {
        status: []const u8 = "",
        cause: []const u8 = "",
        branch: []const u8 = "",
        detail: []const u8 = "",
        @"error": []const u8 = "",
    };
    const rec = std.json.parseFromSliceLeaky(
        Wire,
        r.arena,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: invalid journaled lane check record",
        ) },
    };
    if (rec.status.len == 0 and rec.@"error".len > 0) {
        return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
    }
    const status = std.meta.stringToEnum(LaneCheckStatus, rec.status) orelse {
        return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: unknown journaled lane check status",
        ) };
    };
    return switch (status) {
        .passed => .{ .passed = rec.branch },
        .check_failed => .{ .check_failed = rec.detail },
        .blocked => blk: {
            const cause = std.meta.stringToEnum(BlockCause, rec.cause) orelse {
                return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: unknown journaled lane check block cause",
                ) };
            };
            break :blk .{ .blocked = .{ .blocked = .{
                .cause = cause,
                .detail = try r.gpa.dupe(u8, rec.detail),
            } } };
        },
    };
}

fn run_lane_prove_step(
    r: *Runner,
    effective_kind: run_module.TaskKind,
    work: WorkEval,
    branch: []const u8,
    cycle: u32,
) Allocator.Error!LaneProveOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, LaneProveInput{
        .workflow = @tagName(r.opts.workflow),
        .cycle = cycle,
        .kind = @tagName(effective_kind),
        .child_id = work.child_id,
        .branch = branch,
        .head = work.head,
    }, .{});

    const advance = try r.advance_step(.decide, input_json);
    const ref: journal.StepRef = switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done, .failed => return decode_lane_prove_record(r, st.result orelse "{}"),
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"ok\":false,\"error\":" ++
                        "\"prove step exceeded max attempts after host restart\"}";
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
                        "workflow: prove step exceeded max attempts after host restart",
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

    const target: native.CheckTarget = .{
        .child_id = work.child_id,
        .branch = branch,
        .head = work.head,
    };
    const proof: native.RedGreenProof = if (r.opts.callbacks.check_red_green) |prove_fn|
        prove_fn(r.opts.callbacks.effective_tree_ctx(), r.arena, target) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.arena,
                "workflow check_red_green failed: {t}",
                .{err},
            );
            const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
                .ok = false,
                .@"error" = msg,
            }, .{});
            journal.journal_end(r.opts.db, ref, .{
                .failed = .{ .cause = .@"error", .result = fail_json },
            }, r.opts.now_ms) catch |jerr| {
                std.log.warn("workflow: journal_end on prove error failed: {t}", .{jerr});
            };
            return .{ .failed = try r.gpa.dupe(u8, msg) };
        }
    else if (effective_kind == .fix)
        .{}
    else
        .{ .not_checked_reason = "red/green checker not configured" };

    const eval_res = try native.evaluate_red_green(r.arena, effective_kind, proof);
    return switch (eval_res) {
        .verified => blk: {
            const record_json = try std.json.Stringify.valueAlloc(r.arena, LaneProveRecord{
                .status = @tagName(LaneProveStatus.verified),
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
            break :blk .verified;
        },
        .missing => |detail| blk: {
            const record_json = try std.json.Stringify.valueAlloc(r.arena, LaneProveRecord{
                .status = @tagName(LaneProveStatus.missing),
                .detail = detail,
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
            break :blk .{ .missing = detail };
        },
    };
}

fn decode_lane_prove_record(r: *Runner, raw: []const u8) Allocator.Error!LaneProveOutcome {
    const Wire = struct {
        status: []const u8 = "",
        detail: []const u8 = "",
        @"error": []const u8 = "",
    };
    const rec = std.json.parseFromSliceLeaky(
        Wire,
        r.arena,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: invalid journaled prove record",
        ) },
    };
    if (rec.status.len == 0 and rec.@"error".len > 0) {
        return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
    }
    const status = std.meta.stringToEnum(LaneProveStatus, rec.status) orelse {
        return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: unknown journaled prove status",
        ) };
    };
    return switch (status) {
        .verified => .verified,
        .missing => .{ .missing = rec.detail },
    };
}

fn run_lane_classify_step(
    r: *Runner,
    effective_kind: run_module.TaskKind,
    always_review: bool,
    work: WorkEval,
    branch: []const u8,
    cycle: u32,
) Allocator.Error!LaneClassifyOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, LaneClassifyInput{
        .workflow = @tagName(r.opts.workflow),
        .cycle = cycle,
        .kind = @tagName(effective_kind),
        .child_id = work.child_id,
        .branch = branch,
        .head = work.head,
    }, .{});

    const advance = try r.advance_step(.decide, input_json);
    const ref: journal.StepRef = switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done, .failed => return decode_lane_classify_record(r, st.result orelse "{}"),
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"ok\":false,\"error\":" ++
                        "\"classify step exceeded max attempts after host restart\"}";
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
                        "workflow: classify step exceeded max attempts after host restart",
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

    const target: native.CheckTarget = .{
        .child_id = work.child_id,
        .branch = branch,
        .head = work.head,
    };
    const classification: native.RiskClassification = if (r.opts.callbacks.classify_risk) |risk_fn|
        risk_fn(r.opts.callbacks.effective_tree_ctx(), r.arena, target) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.arena,
                "workflow classify_risk failed: {t}",
                .{err},
            );
            const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
                .ok = false,
                .@"error" = msg,
            }, .{});
            journal.journal_end(r.opts.db, ref, .{
                .failed = .{ .cause = .@"error", .result = fail_json },
            }, r.opts.now_ms) catch |jerr| {
                std.log.warn("workflow: journal_end on classify error failed: {t}", .{jerr});
            };
            return .{ .failed = try r.gpa.dupe(u8, msg) };
        }
    else
        .{};

    const reasons = try classification.evaluate(r.arena);
    const needs_review = always_review or (reasons.len > 0) or (effective_kind == .design);

    const record_json = try std.json.Stringify.valueAlloc(r.arena, LaneClassifyRecord{
        .needs_review = needs_review,
        .reasons = reasons,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
        return .{ .failed = msg };
    };
    return .{ .done = .{ .needs_review = needs_review, .reasons = reasons } };
}

fn decode_lane_classify_record(r: *Runner, raw: []const u8) Allocator.Error!LaneClassifyOutcome {
    const Wire = struct {
        needs_review: bool = false,
        reasons: []const []const u8 = &.{},
        @"error": []const u8 = "",
    };
    const rec = std.json.parseFromSliceLeaky(
        Wire,
        r.arena,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try r.gpa.dupe(
            u8,
            "workflow: invalid journaled classify record",
        ) },
    };
    if (rec.@"error".len > 0) {
        return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
    }
    return .{ .done = .{ .needs_review = rec.needs_review, .reasons = rec.reasons } };
}

const OpenDecisionsInput = struct {
    workflow: []const u8,
    stage: []const u8 = "open_decisions",
    cycle: u32,
    child_id: []const u8,
    branch: []const u8,
    head: []const u8,
};

const OpenDecisionsRecord = struct {
    decisions: []const []const u8 = &.{},
    @"error": []const u8 = "",
};

const OpenDecisionsOutcome = union(enum) {
    done: []const []const u8,
    failed: []u8,
};

fn run_open_decisions_step(
    r: *Runner,
    work: WorkEval,
    branch: []const u8,
    cycle: u32,
) Allocator.Error!OpenDecisionsOutcome {
    const input_json = try std.json.Stringify.valueAlloc(r.arena, OpenDecisionsInput{
        .workflow = @tagName(r.opts.workflow),
        .cycle = cycle,
        .child_id = work.child_id,
        .branch = branch,
        .head = work.head,
    }, .{});

    const advance = try r.advance_step(.decide, input_json);
    const ref: journal.StepRef = switch (advance) {
        .failed => |msg| return .{ .failed = msg },
        .existing => |st| switch (st.state) {
            .done, .failed => {
                const rec = std.json.parseFromSliceLeaky(
                    OpenDecisionsRecord,
                    r.arena,
                    st.result orelse "{}",
                    .{ .ignore_unknown_fields = true },
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .failed = try r.gpa.dupe(
                        u8,
                        "workflow: invalid journaled open decisions record",
                    ) },
                };
                if (rec.@"error".len > 0) {
                    return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
                }
                return .{ .done = rec.decisions };
            },
            .pending, .running => blk: {
                const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                if (st.attempt >= runtime.MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"error\":" ++
                        "\"open decisions step exceeded max attempts after host restart\"}";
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
                        "workflow: open decisions step exceeded max attempts after host restart",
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

    var list: std.ArrayList([]const u8) = .empty;
    for (r.opts.open_decisions) |item| {
        try append_unique_trimmed(r.arena, &list, item);
    }
    if (r.opts.callbacks.collect_open_decisions) |collect_fn| {
        const target: native.CheckTarget = .{
            .child_id = work.child_id,
            .branch = branch,
            .head = work.head,
        };
        const collected = collect_fn(
            r.opts.callbacks.effective_tree_ctx(),
            r.arena,
            target,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.arena,
                "workflow collect_open_decisions failed: {t}",
                .{err},
            );
            const fail_json = try std.json.Stringify.valueAlloc(r.arena, OpenDecisionsRecord{
                .@"error" = msg,
            }, .{});
            journal.journal_end(r.opts.db, ref, .{
                .failed = .{ .cause = .@"error", .result = fail_json },
            }, r.opts.now_ms) catch |jerr| {
                std.log.warn("workflow: journal_end on open decisions error failed: {t}", .{jerr});
            };
            return .{ .failed = try r.gpa.dupe(u8, msg) };
        };
        for (collected) |item| {
            try append_unique_trimmed(r.arena, &list, item);
        }
    }
    try extract_open_decisions_from_text(r.arena, &list, work.answer);
    try extract_open_decisions_from_text(r.arena, &list, work.result);

    const decisions = list.items;
    const record_json = try std.json.Stringify.valueAlloc(r.arena, OpenDecisionsRecord{
        .decisions = decisions,
    }, .{});
    journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
        const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
        return .{ .failed = msg };
    };
    return .{ .done = decisions };
}

fn append_unique_trimmed(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    raw: []const u8,
) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, trimmed)) return;
    }
    try list.append(arena, trimmed);
}

fn extract_open_decisions_from_text(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    text: []const u8,
) Allocator.Error!void {
    if (text.len == 0) return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
            trimmed = std.mem.trim(u8, trimmed[2..], " \t");
        }
        const prefix = "open decision:";
        if (trimmed.len > prefix.len and std.ascii.eqlIgnoreCase(trimmed[0..prefix.len], prefix)) {
            try append_unique_trimmed(arena, list, trimmed[prefix.len..]);
        }
    }
}
