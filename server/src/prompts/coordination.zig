//! Pure-data model-facing coordination text: route refusals, request errors, scheduler notices
//! and next-step hints, subagent tool descriptions/receipts/refusals, and runner coordination
//! templates. Zero runtime or server dependencies.

const std = @import("std");

/// What the parent of a subagent can do with it: the closed set of the calls that a host
/// notice or a status line names. `format` makes the codemode call of each one, and no other
/// text spells one out, so a notice cannot name a call that does not exist. A payload is the id
/// of the subagent.
pub const ParentAction = union(enum) {
    /// Read its phase and reason.
    status: []const u8,
    /// Read its latest calls.
    activity: []const u8,
    /// Read the brief it started from.
    brief: []const u8,
    /// Send it text: this steers a live run and wakes one that waits for a message.
    message: []const u8,
    /// Answer the call it made to its parent; the status names the number of the call.
    reply,
    /// Start it again with text.
    @"resume": []const u8,
    /// End it.
    cancel: []const u8,
    /// Raise the subagents-at-once limit of its tree (the main session only).
    raise_limit,

    pub const Tag = std.meta.Tag(ParentAction);

    /// The id in a text that has no run to name: the line before the text names the run.
    pub const ANY_ID = "...";
    /// Stands for the id while `fmt` doubles the braces of the call.
    const ID_MARK = "\x01";

    /// The call as codemode Lua. Use with `{f}`.
    pub fn format(action: ParentAction, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (action) {
            .status => |id| try w.print("subagent.status{{id=\"{s}\"}}", .{id}),
            .activity => |id| try w.print("subagent.status{{id=\"{s}\", activity=true}}", .{id}),
            .brief => |id| try w.print("subagent.status{{id=\"{s}\", brief=true}}", .{id}),
            .message => |id| try w.print("msg{{to=\"{s}\", text=\"...\"}}", .{id}),
            .reply => try w.writeAll("msg{reply=N, text=\"...\"}"),
            .@"resume" => |id| try w.print(
                "subagent.handoff{{id=\"{s}\", restart=true, text=\"...\"}}",
                .{id},
            ),
            .cancel => |id| try w.print("subagent.cancel{{id=\"{s}\"}}", .{id}),
            .raise_limit => try w.writeAll("subagent.handoff{limit=N}"),
        }
    }

    /// The action of `tag` for the subagent `id`; an action with no payload ignores `id`.
    pub fn of(tag: Tag, id: []const u8) ParentAction {
        return switch (tag) {
            .reply => .reply,
            .raise_limit => .raise_limit,
            inline .status,
            .activity,
            .brief,
            .message,
            .@"resume",
            .cancel,
            => |with_id| @unionInit(ParentAction, @tagName(with_id), id),
        };
    }

    /// The call of `tag` as constant text, with `id` in the place of the subagent.
    pub fn text(comptime tag: Tag, comptime id: []const u8) []const u8 {
        return std.fmt.comptimePrint("{f}", .{comptime of(tag, id)});
    }

    /// The call of `tag` as a part of a format string: its braces are doubled, and `id_hole`
    /// (`{s}`, or `{0s}` for an argument the text names again) takes the id.
    pub fn fmt(comptime tag: Tag, comptime id_hole: []const u8) []const u8 {
        comptime {
            var out: []const u8 = "";
            for (text(tag, ID_MARK)) |byte| {
                const piece: []const u8 = switch (byte) {
                    '{' => "{{",
                    '}' => "}}",
                    ID_MARK[0] => id_hole,
                    else => &.{byte},
                };
                out = out ++ piece;
            }
            return out;
        }
    }
};
/// Route refusal prose and format templates for `server/src/subagent/route.zig`.
pub const route = struct {
    pub const Removed = enum {
        start,
        start_subagent,
        subagent_subagent,
        subagent_reviewer,
        consult,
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
        query,
    };

    const SEVERAL_STEPS = "Several steps: workflow.start{...} (main) or workflow.run{...} " ++
        "(orchestrator).";
    const HOST_CLOSES_STEP =
        "The host closes a workflow step from the child's typed done{} result.";

    pub const REMOVED_TEXT = std.enums.EnumArray(Removed, []const u8).init(.{
        .start = "start{} is removed. One lane: subagent.code{task=...}. " ++
            "Several steps: workflow.start{...}.",
        .start_subagent = "start_subagent{} is removed. Use subagent.code{task=...}.",
        .subagent_subagent = "subagent.subagent{} is removed. Use subagent.<kind>{} " ++
            "(code, fix, investigate, design, docs).",
        .subagent_reviewer = "subagent.reviewer{} is removed. Use subagent.review{of=...}.",
        .consult = "consult{} is removed. Use agent.oracle{question=..., handoff=...}.",
        .plan = "plan{title, steps} is removed. " ++ SEVERAL_STEPS,
        .plan_create = "plan_create{} is removed. " ++ SEVERAL_STEPS,
        .close = "close{} is removed. " ++ HOST_CLOSES_STEP,
        .step_done = "step_done{} is removed. " ++ HOST_CLOSES_STEP,
        .review = "review{} is removed. A reviewer ends with " ++
            "done{status=\"pass\", verdict=\"approve\"|\"changes\", summary=\"...\", " ++
            "blockers={{path=\"...\", line=1, why=\"...\"}}}.",
        .report = "report{} is removed. Use done{...}.",
        .subagent = "subagent{} is removed. Use subagent.status{}, subagent.cancel{}, " ++
            "or subagent.handoff{}.",
        .subagents = "subagents{} is removed. Use subagent.list{}.",
        .subagent_activity = "subagent_activity{} is removed. Use " ++
            "subagent.status{activity=true} (or subagent.status{id=..., activity=true}).",
        .brief_of = "brief_of{} is removed. Use subagent.status{id=..., brief=true}.",
        .wait_subagents = "wait_subagents{} is removed. Use subagent.wait{ids={...}}.",
        .wait_mail = "wait_mail{} is removed. Use wait{mail=true}.",
        .children = "children() is removed. Use subagent.list{}.",
        .handoff = "handoff{} is removed. Use subagent.handoff{id=...}.",
        .subagent_look = "subagent_look{} is removed. Use " ++
            "subagent.status{id=..., activity=true|brief=true}.",
        .query = "query{} is removed. Use files{}, symbols{}, or db{} " ++
            "(all share QueryOpts and return {rows, count, more, qid, text}).",
    });

    pub const DB_UNIFIED =
        "db is a function, not a table. Use db{target=..., sql=...}, " ++
        "db{target=..., schema=true}, or db{from=\"backlog\"|\"lessons\"|\"plans\"|...}.";

    pub const SUBAGENT_STARTS_NOTHING =
        "a subagent starts nothing. Ask your parent: msg{call=true, text=...}.";
    pub const CONSULTANT_STARTS_NOTHING = "start refused: a consultant starts no subagents";
    pub const ORACLE_STARTS_NOTHING =
        "start refused: an oracle only answers the subagents' calls; " ++
        "the main session starts subagents";
    pub const ORCHESTRATOR_NEEDS_WORKFLOW =
        "orchestrator: start subagents inside workflow.run{...}.";
    pub const WRONG_WORKFLOW_FORM_MAIN =
        "workflow.run{} without inline is the orchestrator's form. Use " ++
        "workflow.start{...} (async; its end comes as mail) or " ++
        "workflow.run{..., inline=true} (you run each stage and end it with deliver{}).";
    pub const WRONG_WORKFLOW_FORM_ORCHESTRATOR =
        "workflow.start{} is the main session's form. Use " ++
        "workflow.run{...} or workflow.run{..., inline=true}.";
    pub const WRONG_WORKFLOW_FORM_OTHER_FMT =
        "{t}: not a {t} call. workflow.start{{...}} is for the main session; " ++
        "workflow.run{{...}} is for an orchestrator.";
    pub const WORKFLOW_DRY_RUN_FMT =
        "workflow: the dry run failed, so nothing started: {s}";
    pub const LIMIT_MAIN_ONLY =
        "subagent.handoff: only main sets the tree limit; " ++
        "ask your parent with msg{call=true}.";
    pub const OF_SELF_FMT =
        "Error: subagent.{t}: {s} is your own running run; a run cannot target itself.\n" ++
        "Next step: pass a finished child run id in of=\"<child_id>\" " ++
        "(use subagent.list{{}} to find one).";
    pub const OF_NOT_ENDED_FMT =
        "Error: subagent.{t}: {s} is still running and cannot be targeted until it " ++
        "finishes.\nNext step: wait for it to finish with " ++
        "subagent.wait{{ids={{\"{s}\"}}}}, then call subagent.{t}{{of=\"{s}\", ...}}.";
    pub const OF_NOT_YOURS_FMT = "subagent.{t}: {s} is not in your session tree.";
    pub const NOT_IN_ROLE_HEAD_FMT = "{t}: not a {t} call. {t} uses:";
};

/// Request refusal prose and format templates for `server/src/subagent/requests.zig`.
pub const requests = struct {
    pub const PURGE_MAIN_ONLY = "only the main session runs the purge";
    pub const CLEANUP_UNKNOWN_HOW_FMT = "unknown \"{s}\": keep, discard or retry";
    pub const NO_SUBAGENT_FMT = "no subagent \"{s}\"";
    pub const START_NEEDS_RUN = "start needs a run";
    pub const START_NEEDS_RUN_ID = "start needs a run id";
    pub const RUN_ID_IN_USE = "run id in use";
    pub const DELIVER_VERB_REQUIRED = "deliver{}: verb is required";
    pub const DELIVER_NO_SUCH_WORKFLOW = "deliver{}: no such workflow";
    pub const DELIVER_WORKFLOW_ENDED = "deliver{}: the workflow has ended";
    pub const DELIVER_NO_OPEN_STAGE = "deliver{}: the workflow has no open stage";
    pub const DELIVER_VERB_MISMATCH = "deliver{}: the verb is not the verb of the open stage";
    pub const DELIVER_SAVE_FAILED_FMT = "deliver{{}}: the stage was not saved ({t})";
    pub const NO_SUCH_RUN = "no such run";
    pub const CANCELLED_BY_FMT = "cancelled by {s}";
    pub const WORKFLOW_PATCH_EMPTY_CODE = "workflow.patch: code must be a non-empty string";
    pub const WORKFLOW_PATCH_CODE_CAP = "workflow.patch: code exceeds 64 KiB cap";
    pub const WORKFLOW_PATCH_SAVE_FAILED_FMT =
        "workflow.patch: the new code was not saved ({t}); the run is unchanged";
    pub const WORKFLOW_PATCH_RESUME_FAILED_FMT =
        "workflow.patch: the new code is saved; its resume failed ({t}): " ++
        "workflow.resume{{ref=\"{s}\"}} tries again";
    pub const BAD_MODEL = "bad model: use provider/id";
    pub const MODEL_OR_EFFORT_REQUIRED = "give model, effort or both";
    pub const RENAME_NEEDS_NAME = "rename needs a name";
    pub const CLEANUP_NEEDS_HOW = "cleanup needs how: approve, keep or retry";
    pub const REPORT_NEEDS_STATUS = "report needs a status: pass, issues or blocked";
    pub const BAD_LIMIT_REQUEST = "bad limit request";
    pub const LIMIT_MAIN_ONLY = "only the main session sets its tree's limit";
    pub const TOO_MANY_TREE_LIMITS = "too many tree limits";
};

/// Scheduler mail notices, next-step hints, and control refusals for
/// `server/src/subagent/scheduler.zig`.
pub const scheduler = struct {
    pub const LIMIT_PREFIX = "[ymir limit] ";
    pub const NO_VERDICT_TEXT = "No verdict recorded: this review run ended without a " ++
        "kind=review entry, so its report is not an approval. Resume the reviewer to record its " ++
        "verdict: msg{{to=\"{s}\", text=\"record your verdict\"}}. " ++
        "A verdict you record yourself must come from your own review of the diff; it shows as " ++
        "recorded by you.";
    pub const LOST = "no scheduler held it (its record was lost); its agent is gone";
    pub const CLEANUP_BUSY = "a cleanup check is at work on it; retry in a moment";

    pub const EndCause = enum {
        none,
        done,
        quota,
        login,
        overload,
        connection,
        provider,
        step_limit,
        crash,
        host_restart,
        context_limit,
        tool,
        other,
        start,
        cancelled,
        limit,
        no_report,
    };

    pub const CauseNext = union(enum) {
        none,
        text: []const u8,
        /// The words before the resume call of the run, which `END_NEXT_RESUME_FMT` adds.
        @"resume": []const u8,
    };

    const RESUME_IT = "resume it";

    const READ_ERROR_RETRY =
        "read its error; resume it once the cause is fixed, or do the task another way";

    pub const CAUSE_NEXT = std.enums.EnumArray(EndCause, CauseNext).init(.{
        .none = .none,
        .done = .none,
        .quota = .{ .@"resume" = "wait for the quota reset, then " ++ RESUME_IT },
        .login = .{ .@"resume" = "log in to the provider, then " ++ RESUME_IT },
        .overload = .{ .@"resume" = RESUME_IT },
        .connection = .{ .@"resume" = RESUME_IT },
        .provider = .{ .@"resume" = RESUME_IT },
        .step_limit = .{ .@"resume" = RESUME_IT ++ " to continue" },
        .crash = .{ .text = READ_ERROR_RETRY },
        .host_restart = .{ .@"resume" = RESUME_IT },
        .context_limit = .{ .text = "start a fresh subagent from brief_of{id}" },
        .tool = .{ .text = READ_ERROR_RETRY },
        .other = .{ .text = READ_ERROR_RETRY },
        .start = .{ .text = READ_ERROR_RETRY },
        .cancelled = .none,
        .limit = .{ .text = "read the historical error; resume it if the task still applies" },
        .no_report = .{ .text = "resume it and ask it to end with done{}" },
    });

    pub const END_TEMPORARY_NOT_RESTARTED = "\n\nIt was temporary: not restarted.";
    pub const END_CRASHED_AGAIN_FMT =
        "\n\nIt crashed again after {d} automatic restart(s) (at most {d} in {d} min): it " ++
        "stays down. Resume it (" ++ ParentAction.fmt(.@"resume", ParentAction.ANY_ID) ++
        ") once what kills it is fixed, or do its task another way.";
    /// The words of `CauseNext.resume`, then the id of the run.
    pub const END_NEXT_RESUME_FMT =
        "\nNext: {s}: " ++ ParentAction.fmt(.@"resume", "{s}");
    pub const NUDGE_TEXT_FMT =
        "[ymir_subagent no_report] **{t}** (runId `{s}`){s}{s}\n\nStatus: queued: " ++
        "report_nudge\n" ++
        "Its turn ended without report{{}}; the host asked it once to call report{{}}. Next: " ++
        "wait for its end (it comes next), or steer it (" ++ ParentAction.fmt(.message, "{1s}") ++
        ") or cancel it (" ++ ParentAction.fmt(.cancel, "{1s}") ++ ").\n\nLast text:\n{s}";
    pub const DOWN_TEXT_FMT = "[ymir down] {s} ({t}) ended: {t}";
    pub const DOWN_TEXT_ERROR_FMT = "[ymir down] {s} ({t}) ended: {t} — {s}";
    pub const DRIFT_NOTICE_FMT =
        "[ymir focus] subagent {s} drifts ({t}, past its threshold " ++
        "twice): {s} Read its activity (" ++ ParentAction.fmt(.activity, "{s}") ++
        "), then steer it (" ++ ParentAction.fmt(.message, "{0s}") ++ ") back to one " ++
        "concrete deliverable and check, or one bounded finding for read-only work. Do not " ++
        "force edits or cancel solely on this heuristic.";
    pub const STALL_NOTICE_FMT =
        "[ymir] subagent {s} has said nothing for {d} min while no " ++
        "tool runs (stalled): check on it (" ++ ParentAction.fmt(.status, "{0s}") ++
        "), steer it (" ++ ParentAction.fmt(.message, "{0s}") ++ ") or cancel it (" ++
        ParentAction.fmt(.cancel, "{0s}") ++ ").";
    /// The end of the notice of a long tool call with no progress: the minutes with no output,
    /// then the id of the run.
    pub const LONG_NOTICE_NEXT_FMT =
        ", no output for {0d} min, no wait reason: check on it (" ++
        ParentAction.fmt(.status, "{1s}") ++ "), steer it (" ++
        ParentAction.fmt(.message, "{1s}") ++ ") or cancel it (" ++
        ParentAction.fmt(.cancel, "{1s}") ++ ").";
    pub const IDLE_NOTICE_FMT = "{s} ({s}): idle {d} min, 0 running children";
    pub const CHANGE_MODEL_REFUSED =
        "only the parent or a orchestrator of the subagent can change its model or effort";
    pub const RENAME_REFUSED =
        "only the parent or a orchestrator of the subagent can rename it";
    pub const GIVE_NEEDS_ID = "give needs id";
    pub const GIVE_NEEDS_TO = "give needs to";
    pub const GIVE_SELF_FMT = "cannot give {s} to itself";
    pub const GIVE_NO_SUCH_RUN_FMT = "no such run {s}";
    pub const GIVE_NOT_PARENT_FMT = "only the current parent of {s} can give it away";
    pub const GIVE_NO_SUCH_TARGET_FMT = "no such target run {s}";
    pub const GIVE_TARGET_NOT_LIVE_FMT = "target {s} is not live ({t})";
    pub const GIVE_OTHER_TREE_FMT = "{s} is not in the same session tree as {s}";
    pub const GIVE_DESCENDANT_FMT = "cannot give {s} to its own descendant {s}";
    pub const GIVE_NOTICE_FMT =
        "{s} gave you ownership of {s} ({t}). You are now its parent: you can resume, " ++
        "steer, cancel, wait on, or message it.";
    pub const CANCEL_GUARD_REFUSAL_FMT =
        "{s} has {d} turns and {d} commits ahead of base; pass force=true and a " ++
        "non-empty reason=\"...\" to cancel " ++
        "(subagent.cancel{{id=\"{s}\", force=true, reason=\"...\"}})";
    pub const SLOT_LABEL_MODEL_REFUSAL_FMT =
        "\"{s}\" is a credential slot label, not a provider; use {s}/{s}";
    pub const INLINE_STAGE_PROMPT_FMT =
        "[ymir inline_stage] workflow `{s}` step {d} ({t})\n\n{s}";
    pub const PATCH_NATIVE_REFUSED =
        "workflow.patch: native workflows are built-in Zig and cannot be patched";
};

/// Tool descriptions, receipts, refusals, and handoff templates for
/// `server/src/subagent/tools.zig`.
pub const tools = struct {
    pub const PLAN_DESCRIPTION =
        "Track one multi-step delivery (at most 8 steps). create: title, steps " ++
        "(the first is active). step: set state/brief/who, or append a todo step " ++
        "with title (never combine title with state/brief/who/notes/checks). " ++
        "show: outline (step=N: detail; plan=N: another plan). entry: " ++
        "task/report/review/fix (review needs verdict). decide: what, why, " ++
        "evidence (sha, file:line, doc, URL), result?; later decision=N result=. " ++
        "drop: end what you cannot finish. accept/checks: criteria; another agent " ++
        "checks a subagent's step. continuation: only on an explicit user request, " ++
        "with native approval; text JSON {action: arm|pause|resume|status|cancel, " ++
        "generation, plan, first, last, budget 1-32}.";
    pub const COORD_DESCRIPTION =
        "Data side of the plan{}, start{}, msg{} and subagent.* helpers: " ++
        "JSON with text. Use the helpers.";
    pub const STACKS_DESCRIPTION =
        "Data side of the stacks{} helper: the stack of a running process this agent started," ++
        " top frames per thread. Use stacks{pid=N}.";
    pub const WAIT_DESCRIPTION =
        "End turn until message (arg: sender; its end wakes you too), " ++
        "reply (#id), subagent (id/name), children or timer. seconds: a time limit; only when " ++
        "you must act at that time.";

    pub const ORACLE_PREFIX = "[ymir oracle] ";
    pub const MSG_APPROVAL_REFUSED =
        "msg: a policy approval is ymir's: its code answers it, a message cannot";
    pub const MAIL_APPROVAL_PREFIX = "[ymir approval] ";
    pub const EFFORT_ERROR =
        "subagent: effort must be adaptive, off, low, medium, high or xhigh";
    pub const KIND_ERROR_PREFIX = "subagent: kind must be one of: ";
    pub const AGENT_REMOVED_ERROR =
        "agent is removed; use subagent.code{}, subagent.review{}, subagent.specialist{}, " ++
        "agent.orchestrator{}, or agent.oracle{}";
    pub const WAIT_NOT_SUBAGENT =
        "wait is a subagent's: a orchestrator gets its subagents' " ++
        "messages and ends as they come (keep working, or end your turn).";

    pub const SUBAGENT_NO_ID_INLINE =
        "subagent: caller has no id; cannot open an inline stage.";
    pub const SKILLS_SHAPE_ERROR = "skills must be an array of skill names";
    pub const FORGE_ISSUE_TARGET =
        "Error: GitHub issue target must be a string or integer.\n" ++
        "Next step: pass issue=\"#123\" or issue=123.";
    pub const FORGE_PR_TARGET =
        "Error: GitHub PR target must be a string or integer.\n" ++
        "Next step: pass pr=\"#456\" or pr=456.";
    pub const FORGE_FIX_TARGET =
        "Error: GitHub fix target must be a string or integer.\n" ++
        "Next step: pass fix=\"#123\" or fix=123.";
    pub const FORGE_NO_TRANSPORT =
        "Error: cannot hydrate GitHub target without an HTTP transport.\n" ++
        "Next step: configure coordinator I/O or inject a mock forge fetcher in tests.";

    pub const STEP_TASK_FMT =
        "{s}\n\nYou work on step {d} of plan P{d}. End your work with " ++
        "{s} in codemode (status=\"blocked\" with the reason when " ++
        "you cannot go on); the host closes the step when that result validates as pass. Your " ++
        "final answer becomes the step's report: say what you did, the files and the gate " ++
        "there. Ask the subagent of a step yours uses with msg{{to=...}}; " ++
        "plan{{plan={d}}} shows the plan.\n";

    pub const STARTED_WORKTREE_FMT =
        "in its own git worktree (branch ymir/{s}; status shows its path)";
    pub const STARTED_CWD_FMT = "in {s}, with no worktree of its own";
    pub const STARTED_QUERY_SKIPPED_FMT = " Query skipped: {s}.";
    pub const STARTED_QUERY_DERIVED = " Query derived from the files the task names.";
    pub const STARTED_QUERY_DERIVED_OVER_SKIP =
        "\nQuery derived from the files the task names (query_skip ignored).";
    pub const STARTED_RENAME_HINT_FMT =
        "\nIt needs a name: subagent.handoff{{id=\"{s}\", name=\"...\"}} renames it.";
    pub const STARTED_RECEIPT_FMT =
        "Started {s} ({s}){s} {s}. You get a message when it ends; " ++
        "keep working meanwhile.{s}{s}";

    pub const PLAN_STATE_ERROR =
        "plan.state must be one of: todo, active, done, skipped, blocked";
    pub const PLAN_DROP_NO_OPEN = "plan: no open plan to drop.";
    pub const PLAN_DROP_RECEIPT_FMT =
        "P{d} {s} dropped ({d}/{d} steps done) and removed from the planner.";
    pub const PLAN_DECIDE_NO_OPEN = "plan: this project has no open plan (create one).";
    pub const PLAN_DECIDE_POSITIVE_INT = "plan: decision must be a positive integer";
    pub const PLAN_DECIDE_RESULT_ONLY =
        "plan: decision=N sets only result; a new decision has no decision field.";
    pub const PLAN_DECIDE_NO_DECISION_FMT = "plan: P{d} has no decision D{d}";
    pub const PLAN_DECIDE_RECEIPT_FMT = "P{d} decision D{d} saved";

    pub const STEP_REFUSAL_TOO_MANY_CRITERIA = "accept has at most 8 criteria.";
    pub const STEP_REFUSAL_CHECKER_NOT_ALLOWED =
        "only another agent or the plan's owner may check this step.";
    pub const STEP_REFUSAL_WRITE_FAILED = "planner write failed";
    pub const STEP_REFUSAL_NOTE_TOO_LONG = "check note exceeds 500 bytes.";
    pub const STEP_REFUSAL_NOTES_TOO_LONG = "notes exceed 4096 bytes.";
    pub const STEP_REFUSAL_CRITERION_LINE_FMT =
        "criterion {d} must be a nonempty single line of at most 240 bytes.";
    pub const STEP_REFUSAL_CRITERION_MISSING_FMT =
        "criterion {d} does not exist: the step has {d} (omit checks when it has none).";

    pub const APPROVAL_BAD_ANSWER_FMT =
        "approval refused: answer is allow or deny, not \"{s}\"";
    pub const APPROVAL_NOT_OPEN_FMT = "approval refused: #{d} is no open item of yours";
    pub const APPROVAL_RECEIPT_FMT = "approval #{d}: {t}";
};

/// Runner coordination receipts and refusal templates for
/// `server/src/runner/coordination.zig`.
pub const runner = struct {
    pub const WAIT_RECEIPT = "Waiting: your turn ends here; you go on when it comes.";
    pub const WAIT_JOBS_REFUSAL_FMT =
        "wait refused: your background job {s} still runs, and ending your " ++
        "turn stops it. Wait for it inside your turn: run{{job=\"b{d}\", wait=120}} or " ++
        "wait_for{{path=..., match=..., seconds=...}} in a script, again until it ends; or " ++
        "kill it (run{{job=\"b{d}\", kill=true}}) first.";
    pub const STACK_REFUSED_FMT =
        "stacks: pid {d} is not a running process this agent started";
    pub const BAD_ARGS_FMT = "{t} refused: bad arguments ({t}); {s}";
    pub const MSG_BAD_JSON = "msg: the arguments are not JSON";
    pub const MSG_EMPTY_TEXT = "msg: the text is empty";
    pub const MSG_NOBODY_FMT =
        "msg: nobody to {s} as {s} (\"orchestrator\", parent(), a live subagent's " ++
        "id or name, \"*\" or an array of these)";
    pub const MSG_RESUME_FAILED_FMT = "msg: {s} {s} and did not resume: {s}";
    pub const MSG_RESUMED_RECEIPT_FMT = "{s} {s}: resumed with the message. Done: resume {s}.";

    pub const WORKFLOW_INVALID_JSON = "workflow: invalid JSON arguments";
    pub const WORKFLOW_ARGS_OBJECT = "workflow: arguments must be an object";
    pub const WORKFLOW_ACTION_REQUIRED =
        "workflow: action is required (start, run, resume, or patch)";
    pub const WORKFLOW_ACTION_STRING = "workflow: action must be a string";
    pub const WORKFLOW_ACTION_INVALID =
        "workflow: action must be start, run, resume, or patch";
    pub const WORKFLOW_INLINE_BOOL_FMT = "{s}: inline must be a boolean";
    pub const WORKFLOW_IDEMPOTENCY_STRING_FMT = "{s}: idempotency_key must be a string";
    pub const WORKFLOW_IDEMPOTENCY_BLANK_FMT =
        "{s}: idempotency_key must not be whitespace-only";
    pub const WORKFLOW_SOURCE_REV_FMT =
        "{s}: source_revision must be \"latest\" or \"pinned\"";
    pub const WORKFLOW_EXACTLY_ONE_SOURCE_FMT =
        "{s}: give exactly one of code, path, or name";
};

test {
    std.testing.refAllDecls(route);
    std.testing.refAllDecls(requests);
    std.testing.refAllDecls(scheduler);
    std.testing.refAllDecls(tools);
    std.testing.refAllDecls(runner);
}
