//! The coordination route: one table says which role may make which coordination call, and
//! one function turns a route refusal into its text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const run = @import("run.zig");
const input_check = @import("input_check.zig");
const Role = run.Role;

/// A coordination call, as the route sees it. One tool can give more than one call: a `msg{}`
/// to an ended own child resumes it (`child_resume`).
pub const CoordCall = enum {
    /// A `subagent.<verb>{}` that starts a child.
    start,
    /// `subagent.<verb>{inline=true}`: it returns a stage contract and starts no child.
    subagent_inline,
    /// `subagent.list/status/msg/cancel/wait/handoff/cleanup`.
    subagent_manage,
    /// `plan{}`: show, list, step changes, entries, decisions.
    plan,
    /// `msg{}` to an ended own child: it resumes the child.
    child_resume,
    /// `workflow{}` and `workflow.resume/patch`: the owner's control of a workflow.
    workflow,
    /// `workflow.start{}`: main's async workflow; its end comes as mail.
    workflow_start,
    /// `workflow.run{}` without inline: the orchestrator's workflow.
    workflow_run,
    /// `workflow.run{..., inline=true}` or a leading `--- inline=true`: the caller runs each
    /// stage and ends it with `deliver{}`.
    workflow_inline,
    /// `agent.orchestrator{}`, `agent.oracle{}`, `agent.summarize{}`: main only.
    agent_start,
    /// `agent.status{}`: read-only status of your subagents, allowed for every role.
    agent_read,
    msg,
    done,
    deliver,
    approval,
    decision,
    wait,
    handoff,

    /// True for a call that starts or resumes a run.
    pub fn starts(call: CoordCall) bool {
        return switch (call) {
            .start,
            .child_resume,
            .workflow,
            .workflow_start,
            .workflow_run,
            .workflow_inline,
            .agent_start,
            => true,
            .subagent_inline,
            .subagent_manage,
            .agent_read,
            .plan,
            .msg,
            .done,
            .deliver,
            .approval,
            .decision,
            .wait,
            .handoff,
            => false,
        };
    }

    /// Surface name for refusal prose so internal enum tags never leak to models.
    pub fn display_name(call: CoordCall) []const u8 {
        return switch (call) {
            .start => "subagent start",
            .subagent_inline => "subagent inline",
            .subagent_manage => "subagent management",
            .plan => "plan",
            .child_resume => "subagent resume",
            .workflow => "workflow",
            .workflow_start => "workflow.start",
            .workflow_run => "workflow.run",
            .workflow_inline => "workflow inline",
            .agent_start => "agent start",
            .agent_read => "agent.status",
            .msg => "msg",
            .done => "done",
            .deliver => "deliver",
            .approval => "approval",
            .decision => "decision",
            .wait => "wait",
            .handoff => "handoff",
        };
    }
};

/// A removed coordination call that C3 refuses before any effect.
pub const RemovedCall = enum {
    start,
    start_subagent,
    subagent_subagent,
    subagent_reviewer,
    consult,
    /// `plan{title, steps}`: the plan creation; `plan{}` without them stays.
    plan,
    plan_create,
    close,
    step_done,
    review,
    report,
    subagent,
    subagents,
    subagent_activity,
    brief_of,
    wait_subagents,
    wait_mail,
    children,
    handoff,
    subagent_look,

    /// Parse a bare global or `tools.<name>` removed call name.
    pub fn parse_global(name: []const u8) ?RemovedCall {
        const Global = enum {
            start,
            start_subagent,
            consult,
            plan_create,
            close,
            step_done,
            review,
            report,
            subagent,
            subagents,
            subagent_activity,
            brief_of,
            wait_subagents,
            wait_mail,
            children,
            handoff,
            subagent_look,
        };
        const matched = std.meta.stringToEnum(Global, name) orelse return null;
        return switch (matched) {
            .start => .start,
            .start_subagent => .start_subagent,
            .consult => .consult,
            .plan_create => .plan_create,
            .close => .close,
            .step_done => .step_done,
            .review => .review,
            .report => .report,
            .subagent => .subagent,
            .subagents => .subagents,
            .subagent_activity => .subagent_activity,
            .brief_of => .brief_of,
            .wait_subagents => .wait_subagents,
            .wait_mail => .wait_mail,
            .children => .children,
            .handoff => .handoff,
            .subagent_look => .subagent_look,
        };
    }

    /// Parse a removed `subagent.<field>` call name.
    pub fn parse_subagent_field(field: []const u8) ?RemovedCall {
        const Field = enum { subagent, reviewer };
        const matched = std.meta.stringToEnum(Field, field) orelse return null;
        return switch (matched) {
            .subagent => .subagent_subagent,
            .reviewer => .subagent_reviewer,
        };
    }

    /// The refusal text for a removed call, naming its replacement.
    pub fn refusal_text(removed: RemovedCall) []const u8 {
        return switch (removed) {
            .start => "start{} is removed. One lane: subagent.code{task=...}. " ++
                "Several steps: workflow.start{...}.",
            .start_subagent => "start_subagent{} is removed. Use subagent.code{task=...}.",
            .subagent_subagent => "subagent.subagent{} is removed. Use subagent.<kind>{} " ++
                "(code, fix, investigate, design, docs).",
            .subagent_reviewer => "subagent.reviewer{} is removed. Use subagent.review{of=...}.",
            .consult => "consult{} is removed. Use agent.oracle{question=..., handoff=...}.",
            .plan => "plan{title, steps} is removed. " ++ SEVERAL_STEPS,
            .plan_create => "plan_create{} is removed. " ++ SEVERAL_STEPS,
            .close => "close{} is removed. " ++ HOST_CLOSES_STEP,
            .step_done => "step_done{} is removed. " ++ HOST_CLOSES_STEP,
            .review => "review{} is removed. A reviewer ends with " ++
                "done{status=\"pass\", result={verdict=..., blockers=..., notes=...}}.",
            .report => "report{} is removed. Use done{...}.",
            .subagent => "subagent{} is removed. Use subagent.status{}, subagent.cancel{}, " ++
                "or subagent.handoff{}.",
            .subagents => "subagents{} is removed. Use subagent.list{}.",
            .subagent_activity => "subagent_activity{} is removed. Use " ++
                "subagent.status{activity=true} (or subagent.status{id=..., activity=true}).",
            .brief_of => "brief_of{} is removed. Use subagent.status{id=..., brief=true}.",
            .wait_subagents => "wait_subagents{} is removed. Use subagent.wait{ids={...}}.",
            .wait_mail => "wait_mail{} is removed. Use wait{mail=true}.",
            .children => "children() is removed. Use subagent.list{}.",
            .handoff => "handoff{} is removed. Use subagent.handoff{id=...}.",
            .subagent_look => "subagent_look{} is removed. Use " ++
                "subagent.status{id=..., activity=true|brief=true}.",
        };
    }
};

const SEVERAL_STEPS = "Several steps: workflow.start{...} (main) or workflow.run{...} " ++
    "(orchestrator).";
const HOST_CLOSES_STEP = "The host closes a workflow step from the child's typed done{} result.";

/// A refusal of the route. `text` makes its words.
pub const RouteRefusal = enum {
    /// The role has no such call.
    not_in_role,
    /// A removed coordination call (C3).
    removed,
    /// A subagent, a reviewer or a specialist starts nothing (C6).
    subagent_starts_nothing,
    consultant_starts_nothing,
    oracle_starts_nothing,
    /// An orchestrator starts its children only inside `workflow.run{}` (C5).
    orchestrator_needs_workflow,
    /// A workflow form the role does not use (C7): main starts with `workflow.start{}` or runs
    /// inline; the orchestrator runs with `workflow.run{}`.
    wrong_workflow_form,
    /// The dry run of a workflow failed before any run was created (C21).
    workflow_dry_run,
    /// Only the main session sets the tree's concurrency limit (C14).
    limit_main_only,
    /// `of=` names the caller's own running run; a run cannot target itself.
    of_self,
    /// `of=` names a run that still runs; wait for it first (C9).
    of_not_ended,
    /// `of=` names a run outside the caller's session tree (C9).
    of_not_yours,
};

/// What a refusal text names.
pub const Context = struct {
    role: Role = .main,
    call: CoordCall = .start,
    removed: ?RemovedCall = null,
    /// workflow_dry_run: the line and the reason of the failure.
    detail: []const u8 = "",
    /// of_not_ended / of_not_yours: the start verb.
    verb: input_check.StartVerb = .review,
    /// of_not_ended / of_not_yours: the target run id passed in `of=`.
    target: []const u8 = "",
};

/// True when the role uses this workflow form; every other call is true.
fn workflow_form_allowed(role: Role, call: CoordCall) bool {
    return switch (call) {
        .workflow_start => role == .main,
        .workflow_run => role == .orchestrator,
        .workflow_inline => role == .main or role == .orchestrator,
        .start,
        .subagent_inline,
        .subagent_manage,
        .plan,
        .child_resume,
        .workflow,
        .agent_start,
        .agent_read,
        .msg,
        .done,
        .deliver,
        .approval,
        .decision,
        .wait,
        .handoff,
        => true,
    };
}

/// Top-level `agent.orchestrator/oracle/summarize` starts are main only.
fn agent_start_allowed(role: Role, call: CoordCall) bool {
    return call != .agent_start or role == .main;
}

/// Management verbs beyond `msg`/`wait` belong to starter roles (main, orchestrator, workflow).
fn subagent_manage_allowed(role: Role, call: CoordCall) bool {
    return call != .subagent_manage or start_refusal(role) == null;
}

/// Inline subagent stage verbs belong to starter roles (main, orchestrator, workflow).
fn subagent_inline_allowed(role: Role, call: CoordCall) bool {
    return call != .subagent_inline or start_refusal(role) == null;
}

/// C5: a direct child start by an orchestrator; its children start inside `workflow.run{}`.
fn orchestrator_direct_start(role: Role, call: CoordCall) bool {
    return role == .orchestrator and call == .start;
}

/// The start refusal of a role; null: the role starts runs.
pub fn start_refusal(role: Role) ?RouteRefusal {
    return switch (role) {
        .main, .orchestrator, .workflow => null,
        .subagent, .reviewer, .specialist => .subagent_starts_nothing,
        .consultant => .consultant_starts_nothing,
        .oracle => .oracle_starts_nothing,
    };
}

const ROLE_COUNT = std.enums.values(Role).len;
const CALL_COUNT = std.enums.values(CoordCall).len;

/// The route table, Role x CoordCall. Enforces the per-role coordination matrix (section 6.2):
/// main gets everything except non-inline workflow.run; orchestrator cannot call agent_start or
/// direct subagent starts; workflow cannot call workflow start/run forms or agent_start;
/// non-starter roles get read-only agent_read plus msg/wait and no subagent/workflow verbs.
const TABLE: [ROLE_COUNT][CALL_COUNT]bool = table: {
    @setEvalBranchQuota(4000);
    var table: [ROLE_COUNT][CALL_COUNT]bool = undefined;
    for (std.enums.values(Role)) |role| {
        for (std.enums.values(CoordCall)) |call| {
            table[@backingInt(role)][@backingInt(call)] =
                (!call.starts() or start_refusal(role) == null) and
                workflow_form_allowed(role, call) and
                agent_start_allowed(role, call) and
                subagent_manage_allowed(role, call) and
                subagent_inline_allowed(role, call) and
                !orchestrator_direct_start(role, call);
        }
    }
    break :table table;
};

/// True when the role may make the call.
pub fn allowed(role: Role, call: CoordCall) bool {
    return TABLE[@backingInt(role)][@backingInt(call)];
}

/// The refusal of a call; null: the route admits it.
pub fn check(role: Role, call: CoordCall) ?RouteRefusal {
    if (allowed(role, call)) return null;
    if (call.starts() or call == .subagent_inline) {
        if (start_refusal(role)) |refusal| return refusal;
    }
    if (orchestrator_direct_start(role, call)) return .orchestrator_needs_workflow;
    if (!workflow_form_allowed(role, call)) return .wrong_workflow_form;
    return .not_in_role;
}

/// The one place that makes the words of a route refusal.
pub fn text(arena: Allocator, refusal: RouteRefusal, context: Context) Allocator.Error![]const u8 {
    return switch (refusal) {
        .subagent_starts_nothing => "a subagent starts nothing. Ask your parent: " ++
            "msg{call=true, text=...}.",
        .consultant_starts_nothing => "start refused: a consultant starts no subagents",
        .oracle_starts_nothing => "start refused: an oracle only answers the subagents' calls; " ++
            "the main session starts subagents",
        .orchestrator_needs_workflow => "orchestrator: start subagents inside workflow.run{...}.",
        .removed => @as(RemovedCall, context.removed orelse .start).refusal_text(),
        .wrong_workflow_form => switch (context.role) {
            .main => "workflow.run{} without inline is the orchestrator's form. Use " ++
                "workflow.start{...} (async; its end comes as mail) or " ++
                "workflow.run{..., inline=true} (you run each stage and end it with deliver{}).",
            .orchestrator => "workflow.start{} is the main session's form. Use " ++
                "workflow.run{...} or workflow.run{..., inline=true}.",
            .subagent, .reviewer, .specialist, .consultant, .oracle, .workflow => try arena.print(
                "{t}: not a {t} call. workflow.start{{...}} is for the main session; " ++
                    "workflow.run{{...}} is for an orchestrator.",
                .{ context.call, context.role },
            ),
        },
        .workflow_dry_run => try arena.print(
            "workflow: the dry run failed, so nothing started: {s}",
            .{context.detail},
        ),
        .limit_main_only => "subagent.handoff: only main sets the tree limit; " ++
            "ask your parent with msg{call=true}.",
        .of_self => try arena.print(
            "Error: subagent.{t}: {s} is your own running run; a run cannot target itself.\n" ++
                "Next step: pass a finished child run id in of=\"<child_id>\" " ++
                "(use subagent.list{{}} to find one).",
            .{ context.verb, context.target },
        ),
        .of_not_ended => try arena.print(
            "Error: subagent.{t}: {s} is still running and cannot be targeted until it " ++
                "finishes.\nNext step: wait for it to finish with " ++
                "subagent.wait{{ids={{\"{s}\"}}}}, then call subagent.{t}{{of=\"{s}\", ...}}.",
            .{ context.verb, context.target, context.target, context.verb, context.target },
        ),
        .of_not_yours => try arena.print(
            "subagent.{t}: {s} is not in your session tree.",
            .{ context.verb, context.target },
        ),
        .not_in_role => not_in_role: {
            var out: std.Io.Writer.Allocating = .init(arena);
            const writer = &out.writer;
            const article: []const u8 = switch (context.role) {
                .orchestrator, .oracle => "an",
                else => "a",
            };
            writer.print("{s}: not {s} {t} call. {t} uses:", .{
                context.call.display_name(),
                article,
                context.role,
                context.role,
            }) catch return error.OutOfMemory;
            var first = true;
            for (std.enums.values(CoordCall)) |call| {
                if (!allowed(context.role, call)) continue;
                const separator: []const u8 = if (first) " " else ", ";
                writer.print("{s}{s}", .{ separator, call.display_name() }) catch
                    return error.OutOfMemory;
                first = false;
            }
            writer.writeByte('.') catch return error.OutOfMemory;
            break :not_in_role out.written();
        },
    };
}

test "route: table rows per role" {
    const testing = std.testing;
    // The calls each role may not make; every other call is allowed.
    const NON_STARTER = [_]CoordCall{
        .start,
        .subagent_inline,
        .subagent_manage,
        .child_resume,
        .workflow,
        .workflow_start,
        .workflow_run,
        .workflow_inline,
        .agent_start,
    };
    const MAIN = [_]CoordCall{.workflow_run};
    const ORCHESTRATOR = [_]CoordCall{ .start, .workflow_start, .agent_start };
    const WORKFLOW = [_]CoordCall{ .workflow_start, .workflow_run, .workflow_inline, .agent_start };
    const rows = .{
        .{ Role.main, &MAIN },
        .{ Role.orchestrator, &ORCHESTRATOR },
        .{ Role.workflow, &WORKFLOW },
        .{ Role.subagent, &NON_STARTER },
        .{ Role.reviewer, &NON_STARTER },
        .{ Role.specialist, &NON_STARTER },
        .{ Role.consultant, &NON_STARTER },
        .{ Role.oracle, &NON_STARTER },
    };
    var seen: u32 = 0;
    inline for (rows) |row| {
        seen += 1;
        for (std.enums.values(CoordCall)) |call| {
            const refused = std.mem.findScalar(CoordCall, row[1], call) != null;
            try testing.expectEqual(!refused, allowed(row[0], call));
            if (refused) {
                try testing.expect(check(row[0], call) != null);
            } else {
                try testing.expectEqual(@as(?RouteRefusal, null), check(row[0], call));
            }
        }
    }
    try testing.expectEqual(@as(u32, ROLE_COUNT), seen);

    for ([_]Role{ .subagent, .reviewer, .specialist }) |role| {
        try testing.expectEqual(@as(?RouteRefusal, .subagent_starts_nothing), start_refusal(role));
        try testing.expectEqual(@as(?RouteRefusal, .subagent_starts_nothing), check(role, .start));
    }
    try testing.expectEqual(
        @as(?RouteRefusal, .consultant_starts_nothing),
        check(.consultant, .start),
    );
    try testing.expectEqual(@as(?RouteRefusal, .oracle_starts_nothing), check(.oracle, .workflow));
    for ([_]Role{ .main, .orchestrator, .workflow }) |role| {
        try testing.expectEqual(@as(?RouteRefusal, null), start_refusal(role));
    }
    // C7: main has no plain workflow.run, an orchestrator no workflow.start; both run inline.
    const WRONG: ?RouteRefusal = .wrong_workflow_form;
    try testing.expectEqual(WRONG, check(.main, .workflow_run));
    try testing.expectEqual(WRONG, check(.orchestrator, .workflow_start));
    try testing.expectEqual(@as(?RouteRefusal, null), check(.main, .workflow_start));
    try testing.expectEqual(@as(?RouteRefusal, null), check(.main, .workflow_inline));
    try testing.expectEqual(@as(?RouteRefusal, null), check(.orchestrator, .workflow_run));
    // C5: an orchestrator starts no child directly; a workflow run starts them.
    try testing.expectEqual(
        @as(?RouteRefusal, .orchestrator_needs_workflow),
        check(.orchestrator, .start),
    );
    try testing.expectEqual(@as(?RouteRefusal, null), check(.workflow, .start));
    try testing.expectEqual(@as(?RouteRefusal, null), check(.orchestrator, .workflow_inline));
    try testing.expectEqual(
        @as(?RouteRefusal, .subagent_starts_nothing),
        check(.subagent, .workflow_start),
    );
}

test "route: refusal texts" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try testing.expectEqualStrings(
        "a subagent starts nothing. Ask your parent: msg{call=true, text=...}.",
        try text(arena, .subagent_starts_nothing, .{ .role = .subagent, .call = .start }),
    );
    try testing.expectEqualStrings(
        "subagent start: not a reviewer call. reviewer uses: plan, agent.status, msg, done, " ++
            "deliver, approval, decision, wait, handoff.",
        try text(arena, .not_in_role, .{ .role = .reviewer, .call = .start }),
    );
    try testing.expectEqualStrings(
        "agent start: not an orchestrator call. orchestrator uses: subagent inline, " ++
            "subagent management, plan, subagent resume, workflow, workflow.run, " ++
            "workflow inline, agent.status, msg, done, deliver, approval, decision, wait, " ++
            "handoff.",
        try text(arena, .not_in_role, .{ .role = .orchestrator, .call = .agent_start }),
    );
    try testing.expectEqualStrings(
        "subagent.handoff: only main sets the tree limit; ask your parent with msg{call=true}.",
        try text(arena, .limit_main_only, .{ .role = .subagent, .call = .subagent_manage }),
    );
    try testing.expectEqualStrings(
        "start{} is removed. One lane: subagent.code{task=...}. " ++
            "Several steps: workflow.start{...}.",
        try text(arena, .removed, .{ .removed = .start }),
    );
    try testing.expectEqualStrings(
        "start_subagent{} is removed. Use subagent.code{task=...}.",
        try text(arena, .removed, .{ .removed = .start_subagent }),
    );
    try testing.expectEqualStrings(
        "subagent.subagent{} is removed. Use subagent.<kind>{} " ++
            "(code, fix, investigate, design, docs).",
        try text(arena, .removed, .{ .removed = .subagent_subagent }),
    );
    try testing.expectEqualStrings(
        "subagent.reviewer{} is removed. Use subagent.review{of=...}.",
        try text(arena, .removed, .{ .removed = .subagent_reviewer }),
    );
    try testing.expectEqualStrings(
        "consult{} is removed. Use agent.oracle{question=..., handoff=...}.",
        try text(arena, .removed, .{ .removed = RemovedCall.parse_global("consult").? }),
    );
    const removed_texts = .{
        .{
            RemovedCall.plan,
            "plan{title, steps} is removed. Several steps: workflow.start{...} (main) or " ++
                "workflow.run{...} (orchestrator).",
        },
        .{
            RemovedCall.plan_create,
            "plan_create{} is removed. Several steps: workflow.start{...} (main) or " ++
                "workflow.run{...} (orchestrator).",
        },
        .{
            RemovedCall.close,
            "close{} is removed. The host closes a workflow step from the child's typed " ++
                "done{} result.",
        },
        .{
            RemovedCall.step_done,
            "step_done{} is removed. The host closes a workflow step from the child's typed " ++
                "done{} result.",
        },
        .{
            RemovedCall.review,
            "review{} is removed. A reviewer ends with " ++
                "done{status=\"pass\", result={verdict=..., blockers=..., notes=...}}.",
        },
        .{ RemovedCall.report, "report{} is removed. Use done{...}." },
        .{
            RemovedCall.subagent,
            "subagent{} is removed. Use subagent.status{}, subagent.cancel{}, " ++
                "or subagent.handoff{}.",
        },
        .{ RemovedCall.subagents, "subagents{} is removed. Use subagent.list{}." },
        .{
            RemovedCall.subagent_activity,
            "subagent_activity{} is removed. Use subagent.status{activity=true} " ++
                "(or subagent.status{id=..., activity=true}).",
        },
        .{
            RemovedCall.brief_of,
            "brief_of{} is removed. Use subagent.status{id=..., brief=true}.",
        },
        .{
            RemovedCall.wait_subagents,
            "wait_subagents{} is removed. Use subagent.wait{ids={...}}.",
        },
        .{ RemovedCall.wait_mail, "wait_mail{} is removed. Use wait{mail=true}." },
        .{ RemovedCall.children, "children() is removed. Use subagent.list{}." },
        .{ RemovedCall.handoff, "handoff{} is removed. Use subagent.handoff{id=...}." },
        .{
            RemovedCall.subagent_look,
            "subagent_look{} is removed. Use subagent.status{id=..., activity=true|brief=true}.",
        },
    };
    inline for (removed_texts) |row| {
        try testing.expectEqualStrings(row[1], try text(arena, .removed, .{ .removed = row[0] }));
    }
    for ([_][]const u8{
        "plan_create",
        "close",
        "step_done",
        "review",
        "report",
        "subagent",
        "subagents",
        "subagent_activity",
        "brief_of",
        "wait_subagents",
        "wait_mail",
        "children",
        "handoff",
        "subagent_look",
    }) |name| {
        try testing.expect(RemovedCall.parse_global(name) != null);
    }
    try testing.expectEqual(@as(?RemovedCall, null), RemovedCall.parse_global("plan"));
    try testing.expectEqualStrings(
        "workflow.run{} without inline is the orchestrator's form. Use " ++
            "workflow.start{...} (async; its end comes as mail) or " ++
            "workflow.run{..., inline=true} (you run each stage and end it with deliver{}).",
        try text(arena, .wrong_workflow_form, .{ .role = .main, .call = .workflow_run }),
    );
    try testing.expectEqualStrings(
        "workflow.start{} is the main session's form. Use " ++
            "workflow.run{...} or workflow.run{..., inline=true}.",
        try text(arena, .wrong_workflow_form, .{ .role = .orchestrator, .call = .workflow_start }),
    );
    try testing.expectEqualStrings(
        "orchestrator: start subagents inside workflow.run{...}.",
        try text(arena, .orchestrator_needs_workflow, .{ .role = .orchestrator }),
    );
    try testing.expectEqualStrings(
        "workflow: the dry run failed, so nothing started: workflow:2: boom",
        try text(arena, .workflow_dry_run, .{ .detail = "workflow:2: boom" }),
    );
}

test "route: C9 of_not_ended and of_not_yours format exact text" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "Error: subagent.review: yw_self is your own running run; a run cannot target itself.\n" ++
            "Next step: pass a finished child run id in of=\"<child_id>\" " ++
            "(use subagent.list{} to find one).",
        try text(arena, .of_self, .{ .verb = .review, .target = "yw_self" }),
    );
    try testing.expectEqualStrings(
        "Error: subagent.review: yw_live is still running and cannot be targeted until it " ++
            "finishes.\nNext step: wait for it to finish with " ++
            "subagent.wait{ids={\"yw_live\"}}, then call subagent.review{of=\"yw_live\", ...}.",
        try text(arena, .of_not_ended, .{ .verb = .review, .target = "yw_live" }),
    );
    try testing.expectEqualStrings(
        "subagent.eval: yw_other is not in your session tree.",
        try text(arena, .of_not_yours, .{ .verb = .eval, .target = "yw_other" }),
    );
    try testing.expectEqualStrings(
        "Error: subagent.summarize: yw_sum is still running and cannot be targeted until it " ++
            "finishes.\nNext step: wait for it to finish with " ++
            "subagent.wait{ids={\"yw_sum\"}}, then call subagent.summarize{of=\"yw_sum\", ...}.",
        try text(arena, .of_not_ended, .{ .verb = .summarize, .target = "yw_sum" }),
    );
}

test "route: agent_read allowed for subagent/reviewer while agent_start is main-only" {
    const testing = std.testing;
    // agent_read is read-only and allowed for every role.
    for (std.enums.values(Role)) |role| {
        try testing.expect(allowed(role, .agent_read));
        try testing.expectEqual(@as(?RouteRefusal, null), check(role, .agent_read));
    }
    // agent_start (orchestrator/oracle/summarize) is main-only.
    try testing.expect(allowed(.main, .agent_start));
    try testing.expectEqual(@as(?RouteRefusal, null), check(.main, .agent_start));
    for ([_]Role{
        .orchestrator,
        .workflow,
        .subagent,
        .reviewer,
        .specialist,
        .consultant,
        .oracle,
    }) |role| {
        try testing.expect(!allowed(role, .agent_start));
        try testing.expect(check(role, .agent_start) != null);
    }
    try testing.expectEqual(
        @as(?RouteRefusal, .not_in_role),
        check(.orchestrator, .agent_start),
    );
    try testing.expectEqual(
        @as(?RouteRefusal, .subagent_starts_nothing),
        check(.subagent, .agent_start),
    );
    try testing.expectEqual(
        @as(?RouteRefusal, .subagent_starts_nothing),
        check(.reviewer, .agent_start),
    );
    // Non-starter roles get msg/wait only (no subagent_manage, no subagent_inline, no workflow).
    for ([_]Role{ .subagent, .reviewer, .specialist, .consultant, .oracle }) |role| {
        try testing.expect(allowed(role, .msg));
        try testing.expect(allowed(role, .wait));
        try testing.expect(!allowed(role, .subagent_manage));
        try testing.expect(!allowed(role, .subagent_inline));
        try testing.expect(!allowed(role, .workflow));
    }
}
