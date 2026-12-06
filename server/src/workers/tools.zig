//! The coordination tools (start, worker_start, plan, close, review, msg, wait, query),
//! bound into codemode through its catalog seam. `CoordCatalog` adds them to an inner
//! catalog; a call runs when it starts and its result waits in a slot.
//!
//! `start{}`, `worker_start{}` and `plan{}` steps take the same `policy` field: the policy
//! text becomes the run's worker-chain layer, joined to the caller's own chain, so a child
//! is never wider than its parent.

const Coordinator = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const catalog_module = @import("../codemode/catalog.zig");
const clock_module = @import("../clock.zig");
const run_module = @import("run.zig");
const subagent = @import("subagent.zig");
const db_module = @import("db.zig");
const planner = @import("planner.zig");
const plan_payload = @import("plan_payload.zig");
const requests = @import("requests.zig");
const Scheduler = @import("scheduler.zig");
const store = @import("../store/store.zig");
const paths = @import("../platform/paths.zig");
const start_scout = @import("start_scout.zig");
const worker_name = @import("worker_name.zig");
const git = @import("risk_review.zig").git;
const query_module = @import("query.zig");
const peer = @import("../policy/peer.zig");
const approval_module = @import("../policy/approval.zig");
const age_text = @import("../agent/focus.zig").age_text;
const clip_utf8 = @import("status_push.zig").clip_utf8;
const policy_layers = @import("../policy/layers.zig");
const settings_layers = @import("../settings/layers.zig");
const link = @import("link.zig");
const result_module = @import("result.zig");
const git_facts = @import("git_facts.zig");
const notes_module = @import("../agent/notes.zig");
const harness_catalog = @import("../harness/catalog.zig");
const status_push = @import("status_push.zig");
const nets = @import("../nets/root.zig");
const net_helper = @import("../codemode/net_helper.zig");

const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;
const Run = run_module.Run;

db: db_module.Db,
planner_db: db_module.Db,
session_db: []const u8 = "",
root: []const u8 = "",
global_settings: ?[]const u8 = null,
tree: settings_layers.Tree = .{ .trusted = null },
io: ?std.Io = null,
peer_resolver: ?peer.Resolver = null,
project_id: []const u8 = "",
scout: ?start_scout.Context = null,
control: Control,
clock: clock_module.Clock,
caller: Caller,
/// Seeds run ids: a run id is a hash of this, the time and a counter.
seed: u64,
counter: u64 = 0,
ring: ?*const fn (who: []const u8) void = null,
/// The text of the last refusal, in the arena of that call.
last_refusal: []const u8 = "",
/// Project key for planner.db backlog/request rows; empty falls back to root/cwd.
backlog_project: []const u8 = "",
skills: ?*@import("../runner/skill_session.zig") = null,
workers_thinking: std.atomic.Value(RouteThinking) = .init(.unset),
/// The model of the Workers' reviewer route (`YMIR_WORKERS`); empty: none.
reviewer_route: []const u8 = "",
/// The stop flag of the current call: a blocking tool ends when it is set.
stop: ?*const std.atomic.Value(bool) = null,
/// The current call comes from a codemode script: its texts name the script's helpers, and
/// msg send takes an array `to`.
in_script: bool = false,
/// Borrowed only for the admitted catalog call.
wait_scope: ?catalog_module.WaitScope = null,
/// The caller's policy in force, which a worker's chain takes its denies and asks from.
/// Null: the caller has no policy gate here, and only its own chain (`caller.policy`) counts.
policy: ?policy_layers.ChainSource = null,

pub const Name = enum {
    start,
    worker_start,
    subagent,
    subagent_worker,
    subagent_reviewer,
    subagent_specialist,
    plan,
    close,
    review,
    msg,
    wait,
    consult,
    query,
    approval,
    claim,
    decisions,
    worker,
    ask_user,
    db_query,
    search_index,
    lesson_store,
    proc_stack,
    worker_look,
    coord,
    read_link,
};

/// The tools that give a helper's data as JSON text (db{} and query{}, search{}, lessons{}
/// and lesson{}, stacks{}, worker_activity{}, brief_of{} and report{}). The runner serves
/// each with the code of its helper.
pub const DataTool = enum { db_query, search_index, lesson_store, proc_stack, worker_look, coord };

const START_FIELDS = [_][]const u8{
    "task",
    "kind",
    "name",
    "step",
    "of",
    "policy",
    "model",
    "effort",
    "worktree",
    "group",
    "scout",
    "scout_skip",
    "lessons",
    "agent",
};

const WORKER_SCHEMA =
    "{\"properties\":{\"action\":{\"enum\":[\"start\",\"status\"," ++
    "\"list\",\"wait\",\"steer\",\"cancel\",\"resume\",\"give\",\"link\",\"monitor\"," ++
    "\"cleanup\",\"limit\",\"model\",\"activity\",\"brief\",\"find\"," ++
    "\"delete\",\"orphans\",\"purge\"],\"type\":\"string\"},\"agent\":{\"description\":" ++
    "\"start: agent role (worker or supervisor; default worker)\"," ++
    "\"enum\":[\"worker\",\"supervisor\"]," ++
    "\"type\":\"string\"},\"display_description\":{\"description\":\"UI objective, ≤320 bytes\"," ++
    "\"type\":\"string\"},\"policy\":{\"description\":\"start only: the worker's own pol" ++
    "icy {\\\"rules\\\":[...]}; its deny and ask rules narrow your policy, allows are dr" ++
    "opped\"," ++
    "\"type\":\"object\"},\"display_title\":{\"description\":\"UI title, ≤96 bytes; no" ++
    "t task text\"," ++
    "\"type\":\"string\"},\"scout_skip\":{\"description\":\"start: nonempty reason for a" ++
    " task with no checkout source; refused when the task names checkout files; mutually" ++
    " exclusive with scout\"," ++
    "\"type\":\"string\",\"minLength\":1,\"maxLength\":8192},\"scout\":{" ++
    "\"description\":\"start: required unless the task names checkout files (start runs " ++
    "their scout) or scout_skip gives a reason. 1..4 receiver-l" ++
    "ocal executable recipes (legacy text alone is insufficient); 8 KiB request; 24 KiB " ++
    "bounded result. Runs in receiver checkout before first request; no inheritance. Pas" ++
    "s selected context to supervisors.\"," ++
    "\"type\":\"array\",\"minItems\":1,\"maxItems\":4,\"items\":{" ++
    "\"type\":\"object\",\"oneOf\":[{\"required\":[\"path\"]},{\"required\":[\"paths\"]}" ++
    "],\"additionalProperties\":false,\"properties\":{\"path\":{" ++
    "\"type\":\"string\"},\"paths\":{\"type\":\"array\",\"minItems\":1," ++
    "\"maxItems\":4,\"items\":{\"type\":\"string\"}},\"queries\":{" ++
    "\"type\":\"array\",\"minItems\":1,\"maxItems\":8,\"items\":{" ++
    "\"type\":\"object\"}},\"view\":{\"enum\":[\"compact\",\"full\"]}" ++
    ",\"run\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":8,\"items\":{" ++
    "\"type\":\"string\"}},\"pattern\":{\"type\":\"string\"},\"symbol\":{" ++
    "\"type\":\"string\"},\"mode\":{\"enum\":[\"definitions\",\"tree\"]}" ++
    ",\"depth\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":8}" ++
    ",\"offset\":{\"type\":\"integer\",\"minimum\":0},\"limit\":{" ++
    "\"type\":\"integer\",\"minimum\":1,\"maximum\":20000},\"json\":{" ++
    "\"type\":\"boolean\"},\"watch\":{\"type\":\"boolean\"},\"text\":{" ++
    "\"type\":\"string\"}}}},\"effort\":{\"description\":\"start, model: thinking level;" ++
    " wins over a :thinking suffix\"," ++
    "\"enum\":[\"adaptive\",\"off\",\"minimal\",\"low\",\"medium\",\"high\",\"xhigh\"]," ++
    "\"type\":\"string\"},\"group\":{\"type\":\"string\"},\"id\":{\"description\":\"worker id or name\"," ++
    "\"type\":\"string\"},\"kind\":{\"description\":\"start: task kind\"," ++
    "\"enum\":[\"code\",\"fix\",\"review\",\"investigate\",\"design\",\"docs\",\"integrate\"," ++
    "\"eval\"]," ++
    "\"type\":\"string\"},\"lessons\":{\"description\":\"start: receiver lessons about-query\"," ++
    "\"type\":\"string\"},\"max\":{\"description\":\"limit: workers of your tree at once\"," ++
    "\"type\":\"integer\"},\"metadata\":{\"type\":\"object\"},\"minutes\":{" ++
    "\"description\":\"activity: window, default 20\",\"type\":\"number\"}" ++
    ",\"model\":{\"description\":\"provider/id[:thinking]; start: default yours; model: " ++
    "the new one, it keeps its session\"," ++
    "\"type\":\"string\"},\"name\":{\"type\":\"string\"},\"of\":{\"description\":\"start" ++
    ": the worker this run reviews\"," ++
    "\"type\":\"string\"},\"plan\":{\"type\":\"integer\"},\"priority\":{" ++
    "\"type\":\"integer\"},\"restart\":{\"type\":\"string\"},\"skills\":{" ++
    "\"description\":\"start: skills of its first request\"," ++
    "\"items\":{\"type\":\"string\"},\"type\":\"array\"},\"step\":{" ++
    "\"description\":\"start: the plan step it takes\",\"type\":\"integer\"}" ++
    ",\"strategy\":{\"type\":\"string\"},\"task\":{\"description\":\"start: complete bri" ++
    "ef; no inherited conversation; plain English sentences with normal spaces (\\\"exit" ++
    " 0\\\", not \\\"exit0\\\")\"," ++
    "\"type\":\"string\"},\"text\":{\"description\":\"steer: the message; resume: what n" ++
    "ext; cancel: why\"," ++
    "\"type\":\"string\"},\"timeout\":{\"description\":\"wait: seconds, default 30, max 86400\"," ++
    "\"type\":\"number\"},\"mail\":{\"description\":\"wait: wake on any unread mail and " ++
    "return it\",\"type\":\"boolean\"},\"tree\":{\"description\":\"list: these runs only; " ++
    "find, delet" ++
    "e: me (the runs you command, default) or all (your session's tree)\"," ++
    "\"enum\":[\"me\",\"parent\",\"children\",\"siblings\",\"all\"]," ++
    "\"type\":\"string\"},\"ids\":{\"description\":\"find, delete: run ids or names (orp" ++
    "hans: their yw_ id)\"," ++
    "\"items\":{\"type\":\"string\"},\"type\":\"array\"},\"state\":{" ++
    "\"description\":\"find, delete: queued, running, sleeping, done, failed, cancelled," ++
    " died, live or ended\"," ++
    "\"type\":\"string\"},\"match\":{\"description\":\"find, delete: text in the id, name or task\"," ++
    "\"type\":\"string\"},\"merged\":{\"description\":\"find, delete: its branch is in its base\"," ++
    "\"type\":\"boolean\"},\"has_worktree\":{\"type\":\"boolean\"}" ++
    ",\"has_branch\":{\"type\":\"boolean\"},\"older_than\":{\"description\":\"find, dele" ++
    "te: minutes since its end\"," ++
    "\"type\":\"number\"},\"orphans\":{\"description\":\"find, delete: only ymir/yw_* wo" ++
    "rktrees and branches with no run, and rows whose worktree or branch is gone (orphan" ++
    "s = find with orphans=true)\"," ++
    "\"type\":\"boolean\"},\"leftovers\":{\"description\":\"find, delete, a main session" ++
    " only: the runs of ended sessions project-wide, minimal fields\"," ++
    "\"type\":\"boolean\"},\"dry\":{\"description\":\"delete: show what would go and wha" ++
    "t is refused; purge (main session: ended runs): count only, default true\"," ++
    "\"type\":\"boolean\"},\"discard\":{\"description\":\"delete: also unmerged commits " ++
    "and source changes; the answer gives the head commit to recover them\"," ++
    "\"type\":\"boolean\"},\"expect\":{\"description\":\"delete: the count that must go," ++
    " else nothing goes\"," ++
    "\"type\":\"integer\"},\"to\":{\"description\":\"give: live run id or name in your " ++
    "session tree that takes ownership\",\"type\":\"string\"},\"force\":{\"description\":" ++
    "\"cancel: required with reason when the run has turns or commits ahead of base\"," ++
    "\"type\":\"boolean\"},\"reason\":{\"description\":\"cancel: required with force=true " ++
    "when the run has turns or commits ahead of base\",\"type\":\"string\"},\"worktree\":{" ++
    "\"description\":\"start: own git worktree (ymir" ++
    "/<id>); default true in a git checkout with a commit, false with of; false: your fo" ++
    "lder\"," ++
    "\"type\":\"boolean\"}},\"required\":[\"action\"],\"type\":\"object\"}";

const MSG_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":{\"type\"" ++
    ":\"string\",\"enum\":[\"progress\",\"send\",\"call\",\"reply\",\"read\",\"forward\"" ++
    ",\"sent\"]},\"to\":{\"type\":\"string\"},\"text\":{\"type\":\"string\",\"descriptio" ++
    "n\":\"plain English sentences with normal spaces (\\\"exit 0\\\", not \\\"exit0\\\"" ++
    ")\"},\"urgent\":{\"type\":\"boolean\"},\"id\":{\"type\":\"integer\",\"description\"" ++
    ":\"reply/forward: the message number; read: a call of yours to wait for; sent: a me" ++
    "ssage of yours\"},\"timeout\":{\"type\":\"number\",\"description\":\"read id: secon" ++
    "ds to wait, max 120\"}}}";

const PLAN_DESCRIPTION =
    "Track one multi-step delivery (at most 8 steps). create: title, steps " ++
    "(the first is active). step: set state/brief/who, or append a todo step " ++
    "with title (never combine title with state/brief/who/notes/checks). " ++
    "show: outline (step=N: detail; plan=N: another plan). entry: " ++
    "task/report/review/fix (review needs verdict). decide: what, why, " ++
    "evidence (sha, file:line, doc, URL), result?; later decision=N result=. " ++
    "drop: end what you cannot finish. accept/checks: criteria; another agent " ++
    "checks a worker's step. continuation: only on an explicit user request, " ++
    "with native approval; text JSON {action: arm|pause|resume|status|cancel, " ++
    "generation, plan, first, last, budget 1-32}.";

/// The plan tool's schema, in the bytes the model reads.
const PLAN_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":{\"type\":" ++
    "\"string\",\"enum\":[\"create\",\"step\",\"entry\",\"decide\",\"show\",\"list\",\"dr" ++
    "op\",\"continuation\"]},\"what\":{\"type\":\"string\"},\"why\":{\"type\":\"string\"}" ++
    ",\"evidence\":{\"type\":\"string\"},\"result\":{\"type\":\"string\"},\"decision\":{" ++
    "\"type\":\"integer\"},\"title\":{\"type\":\"string\"},\"summary\":{\"type\":\"string" ++
    "\"},\"kind\":{\"type\":\"string\",\"enum\":[\"task\",\"report\",\"review\",\"fix\"]}" ++
    ",\"text\":{\"type\":\"string\",\"description\":\"entry body\"},\"verdict\":{\"type\"" ++
    ":\"string\",\"enum\":[\"approve\",\"changes\"],\"description\":\"required for review" ++
    " entries only\"},\"steps\":{\"type\":\"array\",\"items\":{\"anyOf\":[{\"type\":\"str" ++
    "ing\"},{\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\"},\"kind\":" ++
    "{\"type\":\"string\",\"enum\":[\"code\",\"fix\",\"review\",\"investigate\",\"design\"," ++
    "\"docs\",\"integrate\",\"eval\"]},\"who\":" ++
    "{\"type\":\"string\"},\"summary\":{\"type\":\"string\"},\"design\":{\"type\":\"boole" ++
    "an\"},\"needs\":{\"type\":\"array\",\"items\":{\"type\":\"integer\"}},\"uses\":{\"ty" ++
    "pe\":\"array\",\"items\":{\"type\":\"integer\"}},\"accept\":{\"type\":\"array\",\"it" ++
    "ems\":{\"type\":\"string\"}},\"skills\":{\"type\":\"array\",\"items\":{\"type\":\"st" ++
    "ring\"}}},\"required\":[\"title\"]}]}},\"plan\":{\"type\":\"integer\",\"description" ++
    "\":\"its number (default: the current plan)\"},\"step\":{\"type\":\"integer\",\"desc" ++
    "ription\":\"1-based; append: default the next\"},\"accept\":{\"type\":\"array\",\"it" ++
    "ems\":{\"type\":\"string\"}},\"checks\":{\"type\":\"array\",\"items\":{\"type\":\"ob" ++
    "ject\",\"required\":[\"n\",\"pass\"],\"properties\":{\"n\":{\"type\":\"integer\",\"d" ++
    "escription\":\"criterion number, not text\"},\"pass\":{\"type\":\"boolean\"},\"note" ++
    "\":{\"type\":\"string\"}}}},\"state\":{\"type\":\"string\",\"enum\":[\"todo\",\"acti" ++
    "ve\",\"done\",\"skipped\",\"blocked\"]},\"brief\":{\"type\":\"string\",\"description" ++
    "\":\"at most 3 lines / 500 chars\"},\"who\":{\"type\":\"string\"},\"needs\":{\"type" ++
    "\":\"array\",\"items\":{\"type\":\"integer\"}},\"uses\":{\"type\":\"array\",\"items" ++
    "\":{\"type\":\"integer\"}},\"skills\":{\"type\":\"array\",\"items\":{\"type\":\"stri" ++
    "ng\"},\"description\":\"installed skill names (at most 4): loaded for the step's own" ++
    "er while it is active\"},\"notes\":{\"type\":\"string\",\"description\":\"step: the " ++
    "step's notes\"},\"all\":{\"type\":\"boolean\",\"description\":\"show step=N: every e" ++
    "ntry\"},\"after\":{\"type\":\"integer\",\"description\":\"show step=N: entries after" ++
    " this id (next: N)\"}}}";

const WORKER_DESCRIPTION =
    "Delegate a finite task; start returns the id, the end comes as mail. In a git checkout w" ++
    "ith a commit, start creates a managed worktree by default and copies configured worktree" ++
    "-include paths. A review run (kind=review or of) never gets its own worktree; with of, " ++
    "it reads the target run's tree. worktree=false uses the caller's tree. The scheduler owns " ++
    "placement, status and cleanup tracking; use cleanup af" ++
    "ter integration instead of manual worktree lifecycle management. Only the parent or supe" ++
    "rvisor acts on a run. wait: until its end or mail worth a turn " ++
    "(default 30 s, max 86400 s); status: stat" ++
    "e, cleanup, worktree, merge, last events; link: couple failures; cleanup: after the merg" ++
    "e; model: switch model; activity: progress (no id: all yours), brief: task, steers, mail" ++
    ", report.";

const MSG_DESCRIPTION =
    "to: worker id/name, supervisor or * (tree). progress: useful history only, no wake; do n" ++
    "ot send routine progress or ACKs. send: next-request delivery; returns each id and state" ++
    " (queued, or undeliverable when the recipient ended); prefix concrete findings with [ymi" ++
    "r finding] and relayed user decisions with [ymir decision] to interrupt a wait. urgent s" ++
    "teers the next request, not cancellation. call: a blocking question; returns at once, th" ++
    "e answer comes as mail. reply: id. read: unread (id: wait for that call). forward: id to" ++
    " your supervisor when you cannot decide; text is your note. sent: your last messages and" ++
    " their states (queued, delivered, answered, undeliverable); id: one.";

/// With a strict schema, codemode takes a typo of a field, drops an unknown field and
/// refuses a missing required field
/// before the call (codemode/tool_fields.zig). An unlisted tool serves the helper of its name.
pub const TOOLS = [_]Tool{
    .{
        .name = "start",
        .listed = false,
        .description = "Start a worker run.",
        .schema_json = schema_of(Coordinator.StartArgs),
        .effect = .agents,
        .fields = &START_FIELDS,
        .strict = true,
    },
    .{
        .name = "worker_start",
        .listed = false,
        .description = "Start a worker run (the agent tool form of start).",
        .schema_json = schema_of(Coordinator.StartArgs),
        .effect = .agents,
        .fields = &START_FIELDS,
        .strict = true,
    },
    subagent.SUBAGENT_TOOL,
    .{
        .name = subagent.SUBAGENT_WORKER_TOOL.name,
        .listed = false,
        .description = subagent.SUBAGENT_WORKER_TOOL.description,
        .schema_json = subagent.SUBAGENT_WORKER_TOOL.schema_json,
        .effect = .agents,
        .fields = subagent.SUBAGENT_WORKER_TOOL.fields,
        .strict = true,
    },
    .{
        .name = subagent.SUBAGENT_REVIEWER_TOOL.name,
        .listed = false,
        .description = subagent.SUBAGENT_REVIEWER_TOOL.description,
        .schema_json = subagent.SUBAGENT_REVIEWER_TOOL.schema_json,
        .effect = .agents,
        .fields = subagent.SUBAGENT_REVIEWER_TOOL.fields,
        .strict = true,
    },
    .{
        .name = subagent.SUBAGENT_SPECIALIST_TOOL.name,
        .listed = false,
        .description = subagent.SUBAGENT_SPECIALIST_TOOL.description,
        .schema_json = subagent.SUBAGENT_SPECIALIST_TOOL.schema_json,
        .effect = .agents,
        .fields = subagent.SUBAGENT_SPECIALIST_TOOL.fields,
        .strict = true,
    },
    .{
        .name = "plan",
        .description = PLAN_DESCRIPTION,
        .schema_json = PLAN_SCHEMA,
        .plan_lists = true,
        .effect = .agents,
        .fields = &.{
            "accept", "action",  "after", "all",   "brief",  "checks",  "decision", "evidence",
            "kind",   "needs",   "notes", "plan",  "result", "skills",  "state",    "step",
            "steps",  "summary", "text",  "title", "uses",   "verdict", "what",     "who",
            "why",
        },
        .strict = true,
    },
    .{
        .name = "close",
        .listed = false,
        .description = "Close a step with one check per criterion.",
        .schema_json = schema_of(Coordinator.CloseArgs),
        .effect = .agents,
        .fields = &.{ "step", "checks" },
        .strict = true,
    },
    .{
        .name = "review",
        .listed = false,
        .description = "Write a review verdict on a step.",
        .schema_json = schema_of(Coordinator.ReviewArgs),
        .effect = .agents,
        .fields = &.{ "verdict", "text", "step" },
        .strict = true,
    },
    .{
        .name = "msg",
        .description = MSG_DESCRIPTION,
        .schema_json = MSG_SCHEMA,
        .effect = .agents,
        .fields = &.{ "action", "id", "kind", "priority", "text", "timeout", "to", "urgent" },
        .strict = true,
    },
    .{
        .name = "wait",
        .listed = false,
        .description = WAIT_DESCRIPTION,
        .schema_json = WAIT_SCHEMA,
        .effect = .agents,
        .fields = &.{ "for", "arg", "seconds" },
    },
    .{
        .name = "consult",
        .description = "Ask a read-only consultant one question; its answer is this call's " ++
            "result. Blocks until it ends or you are stopped. No recursion.",
        .schema_json = CONSULT_SCHEMA,
        .effect = .agents,
        .fields = &.{ "question", "handoff", "context", "model" },
        // Not a harness tool: an unknown field is ignored and a missing question is empty.
        .strict = false,
    },
    .{
        .name = "query",
        .listed = false,
        .description = "Read Ymir's data by entity and field, with no SQL.",
        .schema_json = schema_of(query_module.Args),
        .effect = .read,
        .fields = &.{
            "from", "where", "select", "order", "limit", "count", "group", "of", "project",
        },
        .strict = true,
    },
    .{
        .name = "claim",
        .description = "Claim shared writes in this checkout (paths, folders ending /, globs). " ++
            "Busy claims notify when granted. Release when done; no paths releases all; " ++
            "run end releases claims.",
        .schema_json = CLAIM_SCHEMA,
        .effect = .write,
        .fields = &.{ "action", "paths", "priority" },
        .strict = true,
    },
    .{
        .name = "decisions",
        .description = "Search prior user answers before asking again; may be stale. " ++
            "Page with id/offset.",
        .schema_json = DECISIONS_SCHEMA,
        // Not a read of the workspace: the script trace lists its calls.
        .effect = .process,
        .fields = &.{ "query", "limit", "id", "offset" },
        .strict = true,
    },
    .{
        .name = "worker",
        .description = WORKER_DESCRIPTION,
        .schema_json = WORKER_SCHEMA,
        .effect = .agents,
        .fields = &.{
            "action",       "agent",      "discard", "display_description", "display_title",
            "dry",          "effort",     "expect",  "group",               "has_branch",
            "has_worktree", "id",         "ids",     "kind",                "leftovers",
            "lessons",      "match",      "max",     "merged",              "metadata",
            "minutes",      "model",      "name",    "of",                  "older_than",
            "orphans",      "plan",       "policy",  "priority",            "restart",
            "scout",        "scout_skip", "skills",  "state",               "step",
            "strategy",     "task",       "text",    "timeout",             "tree",
            "worktree",
        },
        .strict = true,
    },
    .{
        .name = "approval",
        .description = "Answer a worker's ask that ymir handed to you ([ymir approval item] " ++
            "#id): allow or deny, with a note.",
        .schema_json = schema_of(Coordinator.ApprovalArgs),
        .effect = .agents,
        .fields = &.{ "id", "answer", "note" },
        .strict = true,
    },
    .{
        .name = "ask_user",
        .description = "Ask a blocking user decision; give concise options and recommend one " ++
            "with a reason. If the user leaves the choice to you, decide and explain.",
        .schema_json = ASK_SCHEMA,
        .effect = .agents,
        .fields = &.{"questions"},
        // Not a harness tool: the card reads each question as it can.
        .strict = false,
    },
    // The data tools: a script calls them; their helpers are the usual form.
    .{
        .name = "search_index",
        .description = SEARCH_INDEX_DESCRIPTION,
        .schema_json = SEARCH_INDEX_SCHEMA,
        .effect = .read,
    },
    .{
        .name = "lesson_store",
        .description = LESSON_STORE_DESCRIPTION,
        .schema_json = LESSON_STORE_SCHEMA,
        .effect = .read,
    },
    .{
        .name = "db_query",
        .description = DB_QUERY_DESCRIPTION,
        .schema_json = DB_QUERY_SCHEMA,
        .effect = .read,
    },
    .{
        .name = "proc_stack",
        .description = PROC_STACK_DESCRIPTION,
        .schema_json = PROC_STACK_SCHEMA,
        // It runs a stack tool on a live process: not a read, so the trace shows it.
        .effect = .process,
    },
    .{
        .name = "worker_look",
        .description = WORKER_LOOK_DESCRIPTION,
        .schema_json = WORKER_LOOK_SCHEMA,
        .effect = .read,
    },
    .{
        .name = "coord",
        .description = COORD_DESCRIPTION,
        .schema_json = COORD_SCHEMA,
        .effect = .agents,
    },
    .{
        .name = "read_link",
        .description = link.DESCRIPTION,
        .schema_json = link.SCHEMA,
        // Not a read of the workspace: the script trace lists its calls.
        .effect = .process,
        .fields = &.{"link"},
        .strict = true,
    },
};

/// The data side of the coordination helpers: the verb names the helper that serves the call.
pub const COORD_DESCRIPTION = "Data side of the plan{}, start{}, close{}, review{}, msg{} and " ++
    "worker{} helpers: JSON with text. Use the helpers.";
pub const COORD_SCHEMA = "{\"type\":\"object\",\"required\":[\"verb\"],\"properties\":{\"verb\":" ++
    "{\"type\":\"string\",\"enum\":[\"plan\",\"start\",\"close\",\"review\",\"msg\",\"worker\"]}}}";

const PROC_STACK_DESCRIPTION =
    "Data side of the stacks{} helper: the stack of a running process this agent started," ++
    " top frames per thread. Use stacks{pid=N}.";
const PROC_STACK_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"pid\"],\"properties\":{\"pid\":{\"type\":\"inte" ++
    "ger\"}}}";

const WORKER_LOOK_DESCRIPTION =
    "Data side of the worker_activity{}, brief_of{} and report{} helpers: a worker's prog" ++
    "ress, its brief or its result as JSON. Use the helpers.";
const WORKER_LOOK_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":{\"type\":" ++
    "\"string\",\"enum\":[\"activity\",\"brief\",\"report\",\"result\"]},\"id\":{\"type\"" ++
    ":\"string\",\"description\":\"run id or name; activity without id: each live worker " ++
    "of yours\"},\"minutes\":{\"type\":\"number\",\"description\":\"activity: the window," ++
    " default 20\"},\"status\":{\"type\":\"string\",\"enum\":[\"pass\",\"issues\",\"block" ++
    "ed\"]},\"summary\":{\"type\":\"string\"},\"checks\":{\"type\":\"array\",\"items\":{" ++
    "\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"},\"exit\":{\"type\"" ++
    ":\"integer\"}}}},\"issues\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"n" ++
    "ot_checked\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"red_green\":{\"t" ++
    "ype\":\"array\",\"description\":\"regression tests: \\\"pkg.test_name\\\"\"},\"red_g" ++
    "reen_verify\":{\"type\":\"boolean\"}}}";

const DB_QUERY_DESCRIPTION =
    "Data side of the db{} and transcript{} helpers: one read-only SELECT on a ymir datab" ++
    "ase as JSON rows. Use db{}.";
const DB_QUERY_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"sql\"],\"properties\":{\"name\":{\"type\":\"str" ++
    "ing\",\"description\":\"project | session | planner | a session or run id | a .db pa" ++
    "th\"},\"sql\":{\"type\":\"string\"},\"schema\":{\"type\":\"boolean\",\"description\"" ++
    ":\"the tables and columns, with the project's db notes\"},\"args\":{\"type\":\"array" ++
    "\"},\"limit\":{\"type\":\"integer\"}}}";

const SEARCH_INDEX_DESCRIPTION =
    "Data side of the search{} helper: ranked hits over lessons, plan entries and worker " ++
    "reports. Use search{}.";
const SEARCH_INDEX_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"query\"],\"properties\":{\"query\":{\"type\":\"" ++
    "string\"},\"in\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"less" ++
    "ons\",\"plans\",\"reports\"]}},\"limit\":{\"type\":\"integer\"}}}";

const LESSON_STORE_DESCRIPTION =
    "Data side of the lessons{} and lesson{} helpers: find, read and write the project's " ++
    "lessons. Use lessons{} and lesson{}.";
const LESSON_STORE_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":{\"type\":" ++
    "\"string\",\"enum\":[\"find\",\"get\",\"write\"]},\"about\":{\"type\":\"string\"},\"" ++
    "file\":{\"type\":\"string\"},\"symbol\":{\"type\":\"string\"},\"since\":{\"type\":\"" ++
    "string\"},\"topic\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"},\"id\":{" ++
    "\"type\":\"integer\"},\"full\":{\"type\":\"boolean\"},\"title\":{\"type\":\"string\"" ++
    "},\"symptom\":{\"type\":\"string\"},\"cause\":{\"type\":\"string\"},\"fix\":{\"type" ++
    "\":\"string\"},\"body\":{\"type\":\"string\"},\"cites\":{\"type\":\"array\",\"items" ++
    "\":{\"type\":\"string\"}},\"verified\":{\"type\":\"boolean\"}}}";

/// The ask_user tool's schema, in the bytes the model reads.
const ASK_SCHEMA = "{\"type\":\"object\",\"required\":[\"questions\"],\"properties\":{" ++
    "\"questions\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":8,\"items\":{\"type\":" ++
    "\"object\",\"required\":[\"question\"],\"properties\":{\"question\":{\"type\":\"string\"}," ++
    "\"header\":{\"type\":\"string\",\"description\":\"1-3 words\"},\"context\":{\"type\":" ++
    "\"string\"},\"kind\":{\"type\":\"string\",\"enum\":[\"choice\",\"confirm\",\"number\"," ++
    "\"rank\",\"text\"]},\"multi\":{\"type\":\"boolean\"},\"allow_other\":{\"type\":" ++
    "\"boolean\"},\"recommendation\":{\"type\":\"string\"},\"min\":{\"type\":\"number\"}," ++
    "\"max\":{\"type\":\"number\"},\"unit\":{\"type\":\"string\"},\"options\":{\"type\":" ++
    "\"array\",\"maxItems\":500,\"items\":{\"type\":\"object\",\"required\":[\"label\"]," ++
    "\"properties\":{\"label\":{\"type\":\"string\"},\"description\":{\"type\":\"string\"}," ++
    "\"recommended\":{\"type\":\"boolean\"},\"preview\":{\"type\":\"object\",\"properties\":" ++
    "{\"kind\":{\"type\":\"string\",\"enum\":[\"code\",\"diff\",\"command\",\"text\"]}," ++
    "\"text\":{\"type\":\"string\"},\"lang\":{\"type\":\"string\"}}}}}}}}}}}";

/// The JSON schema of the arguments struct `T`: one property per field, and a field with no
/// default is required.
fn schema_of(comptime T: type) []const u8 {
    comptime {
        const info = @typeInfo(T).@"struct";
        var properties: []const u8 = "";
        var required: []const u8 = "";
        for (info.field_names, info.field_types, info.field_attrs) |name, field_type, attrs| {
            if (properties.len > 0) properties = properties ++ ",";
            properties = properties ++ "\"" ++ name ++ "\":" ++ value_schema(field_type);
            if (attrs.default_value_ptr != null) continue;
            if (required.len > 0) required = required ++ ",";
            required = required ++ "\"" ++ name ++ "\"";
        }
        const tail = if (required.len > 0) ",\"required\":[" ++ required ++ "]" else "";
        return "{\"type\":\"object\",\"properties\":{" ++ properties ++ "}" ++ tail ++ "}";
    }
}

/// The schema of one field type; an optional `std.json.Value` takes any JSON.
fn value_schema(comptime T: type) []const u8 {
    if (T == std.json.Value) return "{\"type\":\"string\"}";
    return switch (@typeInfo(T)) {
        .bool => "{\"type\":\"boolean\"}",
        .int => "{\"type\":\"integer\"}",
        .optional => "{}",
        .pointer => |pointer| if (pointer.child == u8)
            "{\"type\":\"string\"}"
        else
            "{\"type\":\"array\",\"items\":" ++ value_schema(pointer.child) ++ "}",
        .@"struct" => schema_of(T),
        .@"enum" => |info| blk: {
            var choices: []const u8 = "";
            for (info.field_names) |name| {
                if (choices.len != 0) choices = choices ++ ",";
                choices = choices ++ "\"" ++ name ++ "\"";
            }
            break :blk "{\"type\":\"string\",\"enum\":[" ++ choices ++ "]}";
        },
        else => @compileError("no schema for the field type " ++ @typeName(T)),
    };
}

/// Sends a request to the scheduler and returns its reply: in the host process directly,
/// in a runner process through request rows (`requests.zig`).
/// The failures of a request: its rows, its reply, or no reply in time.
pub const RequestError = db_module.Error || Scheduler.Error || ArgsError || error{NoReply};
/// The failures of a context seed: no caller context here, its folder, or its session.db.
pub const SeedError = store.OpenError || paths.Error || std.Io.Dir.CreateDirPathError ||
    error{ NoContext, BadRow, TooLarge };
/// The failures of the JSON arguments of a call.
const ArgsError = std.json.ParseError(std.json.Scanner);
/// The failures of one call; `call` makes the result text of each.
const CallError = RequestError || SeedError || planner.Error || std.Io.Writer.Error ||
    error{Refused};

pub const Control = struct {
    context: *anyopaque,
    request_fn: *const fn (context: *anyopaque, arena: Allocator, request: requests
        .Request) RequestError!requests.Reply,

    /// The active parent model, used only when a worker start does not name one.
    start_model_fn: ?*const fn (*anyopaque, Allocator) Allocator.Error![]const u8 = null,

    /// Sleeps until a ring or `timeout_ms`; a blocking tool (consult) reads its rows again
    /// after it. Null: no blocking tools here.
    wait_fn: ?*const fn (context: *anyopaque, timeout_ms: i64) void = null,

    /// Writes the caller's context as the history of run `id` before its start (consult
    /// `context=full`). Null: the caller's context is not here.
    seed_fn: ?*const fn (context: *anyopaque, arena: Allocator, id: []const u8) SeedError!void =
        null,

    claim_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        args_json: []const u8,
    ) Allocator.Error!Result = null,

    msg_fn: ?MsgFn = null,

    worker_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        args_json: []const u8,
    ) Allocator.Error!Result = null,

    decisions_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        args_json: []const u8,
    ) Allocator.Error!Result = null,

    /// Ends a worker's turn in `wait` after its batch, or refuses why it cannot (a background
    /// job would stop). Null: this runner has no turn to end, as a session's.
    turn_wait_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        wait: TurnWait,
    ) Allocator.Error!Result = null,

    /// Asks the user on the question card and waits for the answer or `stop`.
    ask_user_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        args_json: []const u8,
        stop: *const std.atomic.Value(bool),
    ) Allocator.Error!Result = null,

    /// Runs a data tool with the code of its helper and waits for it or `stop`.
    data_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        tool: DataTool,
        args_json: []const u8,
        stop: *const std.atomic.Value(bool),
    ) Allocator.Error!Result = null,

    fn start_model(
        control: Control,
        arena: Allocator,
        explicit: []const u8,
    ) Allocator.Error![]const u8 {
        if (explicit.len > 0) return explicit;
        const get = control.start_model_fn orelse return "";
        return get(control.context, arena);
    }

    fn request(
        control: Control,
        arena: Allocator,
        req: requests.Request,
    ) RequestError!requests.Reply {
        return control.request_fn(control.context, arena, req);
    }
};

/// What the caller is: it decides which coordination tools it may use.
pub const Role = run_module.Role;

/// The brief at the head of a consultant's task.
const CONSULT_BRIEF = "You are a read-only consultant. Another agent (the caller) waits for " ++
    "your answer in the same step. Your final message is the answer: make it direct and " ++
    "complete, with file paths and line numbers where they help. Read what you need, but do " ++
    "not edit or write files, do not start workers and do not ask another consultant.";
/// The brief's addition when the consultant starts from the caller's context.
const CONSULT_FULL = " Your context above is the caller's own context up to this question.";
/// What a consultant starts from: the handoff text only, or the caller's context too.
const ConsultContext = enum { handoff, full };
/// The longest a consult waits for its consultant, and the reads of its row at most.
const CONSULT_WAIT_NS: u64 = 2 * std.time.ns_per_hour;
const CONSULT_ROUNDS_MAX: u32 = 100_000;
const CONSULT_SLICE_MS: i64 = 500;
/// The head of the notice that tells main what its oracle answered.
pub const ORACLE_PREFIX = "[ymir oracle] ";
/// msg's refusal of an approval's wake mail or its prefix.
pub const MSG_APPROVAL_REFUSED =
    "msg: a policy approval is ymir's: its code answers it, a message cannot";

/// A text that a model could take for ymir's approval mail (a wake or an item): its head is
/// `[ymir approval` in any case, after any leading white space.
fn approval_like(text: []const u8) bool {
    const head = std.mem.trimStart(u8, text, " \t\r\n");
    return std.ascii.startsWithIgnoreCase(head, "[ymir approval");
}

/// Closed set of symbolic msg recipients.
pub const RecipientAlias = enum {
    supervisor,
    parent,
    main,
};

/// The msg recipient that names the caller's parent.
const SUPERVISOR = @tagName(RecipientAlias.supervisor);

/// Who calls the tools.
pub const Caller = struct {
    /// The caller's run id, or `sup:<session>` for a session.
    id: []const u8,
    session: []const u8,
    cwd: []const u8,
    /// The caller's own worker chain (JSON policy text); empty: none.
    policy: []const u8 = "",
    role: Role = .main,
    /// The plan the caller owns or works on; 0: none.
    plan: i64 = 0,
};

/// Runs one tool call; the texts go in `arena`.
pub fn call(
    coordinator: *Coordinator,
    arena: Allocator,
    name: Name,
    args_json: []const u8,
) Allocator.Error!Result {
    const start_fields = @import("../codemode/start_fields.zig");
    const form: ?start_fields.Form = switch (name) {
        .start => .start,
        .worker_start => .worker_start,
        .subagent,
        .subagent_worker,
        .subagent_reviewer,
        .subagent_specialist,
        .plan,
        .close,
        .review,
        .msg,
        .wait,
        .query,
        .consult,
        .approval,
        .claim,
        .decisions,
        .worker,
        .ask_user,
        .db_query,
        .search_index,
        .lesson_store,
        .proc_stack,
        .worker_look,
        .coord,
        .read_link,
        => null,
    };
    if (form) |start_form| {
        if (try start_fields.unknown(arena, start_form, args_json)) |refusal| {
            return .{ .text = refusal, .failed = true };
        }
    }
    return coordinator.dispatch(arena, name, args_json) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Refused => .{ .text = coordinator.last_refusal, .failed = true },
        error.UnknownField,
        error.MissingField,
        error.UnexpectedToken,
        error.InvalidCharacter,
        error.Overflow,
        error.InvalidNumber,
        error.InvalidEnumTag,
        error.SyntaxError,
        error.UnexpectedEndOfInput,
        error.DuplicateField,
        error.LengthMismatch,
        => .{
            .text = try arena.print(
                "{s} refused: bad arguments ({t})",
                .{ @tagName(name), err },
            ),
            .failed = true,
        },
        // Every other failure is named by its error.
        else => .{ .text = try arena.print(
            "{s} failed: {t}",
            .{ @tagName(name), err },
        ), .failed = true },
    };
}

fn refuse(
    coordinator: *Coordinator,
    arena: Allocator,
    comptime format: []const u8,
    args: anytype,
) error{ Refused, OutOfMemory } {
    coordinator.last_refusal = try arena.print(format, args);
    return error.Refused;
}

fn dispatch(
    coordinator: *Coordinator,
    arena: Allocator,
    name: Name,
    args_json: []const u8,
) CallError!Result {
    return switch (name) {
        .start, .worker_start => coordinator.start(arena, try parse(StartArgs, arena, args_json)),
        .subagent => coordinator.subagent_start(arena, null, args_json),
        .subagent_worker => coordinator.subagent_start(arena, .worker, args_json),
        .subagent_reviewer => coordinator.subagent_start(arena, .reviewer, args_json),
        .subagent_specialist => coordinator.subagent_start(arena, .specialist, args_json),
        .plan => if (try plan_payload.check(arena, PLAN_SCHEMA, args_json)) |problem|
            coordinator.refuse(arena, "{s}", .{problem})
        else
            coordinator.plan(arena, try parse(PlanArgs, arena, args_json)),
        .close => coordinator.close(arena, try parse(CloseArgs, arena, args_json)),
        .review => coordinator.review(arena, try parse(ReviewArgs, arena, args_json)),
        .msg => coordinator.dispatch_msg(arena, args_json),
        .wait => coordinator.wait(arena, args_json),
        .query => query_module.run(
            coordinator.query_place(),
            arena,
            try parse(query_module.Args, arena, args_json),
        ),
        .consult => {
            if (removed_consult_key(arena, args_json)) |key| return coordinator.refuse(
                arena,
                "consult: {s} has been removed with worker budgets",
                .{key},
            );
            return coordinator.consult(arena, try parse_lenient(ConsultArgs, arena, args_json));
        },
        .approval => coordinator.approval(arena, try parse(ApprovalArgs, arena, args_json)),
        .claim => if (coordinator.control.claim_fn) |claim|
            claim(coordinator.control.context, arena, args_json)
        else
            .{ .text = "claim: not available in this server yet", .failed = true },
        .worker => if (coordinator.control.worker_fn) |worker|
            worker(coordinator.control.context, arena, args_json)
        else
            .{ .text = "worker: not available in this server yet", .failed = true },
        .decisions => if (coordinator.control.decisions_fn) |read|
            read(coordinator.control.context, arena, args_json)
        else
            .{ .text = "Decision records unavailable.", .failed = true },
        .ask_user => if (coordinator.control.ask_user_fn) |ask|
            ask(coordinator.control.context, arena, args_json, coordinator.stop orelse &NO_STOP)
        else
            .{ .text = "ask_user: not available in this server yet", .failed = true },
        inline .db_query,
        .search_index,
        .lesson_store,
        .proc_stack,
        .worker_look,
        .coord,
        => |tool| data: {
            const data = coordinator.control.data_fn orelse break :data .{
                .text = @tagName(tool) ++ ": not available in this server yet",
                .failed = true,
            };
            break :data data(
                coordinator.control.context,
                arena,
                @field(DataTool, @tagName(tool)),
                args_json,
                coordinator.stop orelse &NO_STOP,
            );
        },
        .read_link => link.tool_in(
            arena,
            coordinator.query_place(),
            try coordinator.runs_dir(arena),
            args_json,
        ),
    };
}

/// The folder of the worker runs: `runs` beside the project's database.
fn runs_dir(coordinator: Coordinator, arena: Allocator) Allocator.Error![]const u8 {
    const folder = std.fs.path.dirname(coordinator.db.filename()) orelse return "";
    return std.fs.path.join(arena, &.{ folder, "runs" });
}

/// The stop flag of a call that has none: it never stops.
const NO_STOP: std.atomic.Value(bool) = .init(false);

/// Refuses a start of workers by a caller that may not start them.
fn may_start(coordinator: *Coordinator, arena: Allocator) error{ Refused, OutOfMemory }!void {
    switch (coordinator.caller.role) {
        .consultant => return coordinator.refuse(
            arena,
            "start refused: a consultant starts no workers",
            .{},
        ),
        .oracle => return coordinator.refuse(
            arena,
            "start refused: an oracle only answers the workers' calls; the main session starts " ++
                "workers",
            .{},
        ),
        .main, .orchestrator, .worker, .reviewer, .specialist => {},
    }
}

pub const ClaimArgs = struct {
    action: enum { claim, release },
    paths: []const []const u8 = &.{},
    priority: i64 = 0,
};

/// The claim tool's schema, in the bytes the model reads.
const CLAIM_SCHEMA = "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":" ++
    "{\"type\":\"string\",\"enum\":[\"claim\",\"release\"]},\"paths\":{\"type\":\"array\"," ++
    "\"items\":{\"type\":\"string\"}},\"priority\":{\"type\":\"integer\"}}}";

/// The decisions tool's schema, in the bytes the model reads.
const DECISIONS_SCHEMA = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}," ++
    "\"limit\":{\"type\":\"integer\",\"maximum\":20},\"id\":{\"type\":\"string\"},\"offset\":" ++
    "{\"type\":\"integer\",\"minimum\":0}}}";

pub const DecisionsArgs = struct {
    query: []const u8 = "",
    limit: i64 = 0,
    id: []const u8 = "",
    offset: i64 = 0,
};

/// The consult tool's schema, in the bytes the model reads.
const CONSULT_SCHEMA = "{\"properties\":{\"context\":{\"description\":\"full: it starts from " ++
    "your context; default handoff\",\"enum\":[\"handoff\",\"full\"],\"type\":\"string\"}," ++
    "\"handoff\":{\"description\":\"what it needs: decisions, constraints, paths and lines, " ++
    "what you tried; a few thousand tokens at most\",\"type\":\"string\"},\"model\":" ++
    "{\"description\":\"provider/id[:thinking]; default: yours at thinking high\",\"type\":" ++
    "\"string\"},\"question\":{\"type\":\"string\"}},\"required\":[\"question\"]," ++
    "\"type\":\"object\"}";

/// The removed budget key a consult call gives, in the order the reference checks them;
/// a codemode call refuses them before the call (`removed_control`).
fn removed_consult_key(arena: Allocator, args_json: []const u8) ?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch
        return null;
    if (value != .object) return null;
    for ([_][]const u8{ "max_minutes", "max_cost" }) |key| {
        if (value.object.contains(key)) return key;
    }
    return null;
}

const ConsultArgs = struct {
    question: []const u8 = "",
    handoff: []const u8 = "",
    context: []const u8 = "",
    model: []const u8 = "",
};

/// Starts a read-only consultant run, waits for its end and returns its answer. With
/// `context=full` the consultant's history is the caller's context, written before the start.
fn consult(coordinator: *Coordinator, arena: Allocator, args: ConsultArgs) CallError!Result {
    switch (coordinator.caller.role) {
        .oracle => return coordinator.refuse(
            arena,
            "consult: an oracle only answers the workers' calls",
            .{},
        ),
        .consultant => return coordinator.refuse(
            arena,
            "consult: a consultant asks no consultant (no recursion)",
            .{},
        ),
        .main, .orchestrator, .worker, .reviewer, .specialist => {},
    }
    const question = std.mem.trim(u8, args.question, " \t\r\n");
    if (question.len == 0) return coordinator.refuse(arena, "consult: the question is empty", .{});
    const mode: ConsultContext = if (args.context.len == 0) .handoff else std.meta.stringToEnum(
        ConsultContext,
        args.context,
    ) orelse
        return coordinator.refuse(
            arena,
            "consult: context is handoff or full, not \"{s}\"",
            .{args.context},
        );
    const model = std.mem.trim(u8, args.model, " \t\r\n");
    if (model.len > 0 and !requests.valid_model(model)) return coordinator.refuse(
        arena,
        "consult: model: {s} is not provider/id",
        .{try link.quote_alloc(arena, model)},
    );
    const wait_fn = coordinator.control.wait_fn orelse return coordinator.refuse(
        arena,
        "consult: no host to wait on here",
        .{},
    );
    var task: std.Io.Writer.Allocating = .init(arena);
    try task.writer.writeAll(CONSULT_BRIEF);
    if (mode == .full) try task.writer.writeAll(CONSULT_FULL);
    try task.writer.print("\n\nQuestion:\n{s}", .{question});
    if (std.mem.trim(u8, args.handoff, " \t\r\n").len != 0) try task.writer.print(
        "\n\nHandoff from the caller:\n{s}",
        .{args.handoff},
    );
    var buffer: [19]u8 = undefined;
    const id = try arena.dupe(u8, coordinator.new_id(&buffer));
    if (mode == .full) {
        const seed_fn = coordinator.control.seed_fn orelse return coordinator.refuse(
            arena,
            "consult: the caller's context cannot be written for the consultant",
            .{},
        );
        seed_fn(coordinator.control.context, arena, id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return coordinator.refuse(
                arena,
                "consult: the caller's context cannot be written for the consultant ({t})",
                .{err},
            ),
        };
    }
    const now = coordinator.clock.wall_ms();
    const run: Run = .{
        .id = id,
        .parent = coordinator.caller.id,
        .cwd = coordinator.caller.cwd,
        .task = task.written(),
        .role = .consultant,
        // No model given: the caller's own.
        .model = try coordinator.control.start_model(arena, model),
        .policy = coordinator.caller.policy,
        .security = .read_only,
        // A death is the answer's failure, not a resume this wait would not see.
        .restart = .temporary,
        .created_ms = now,
    };
    const reply = try coordinator.control.request(arena, .{ .kind = .start, .run = run });
    if (!reply.ok) return coordinator.refuse(
        arena,
        "consult: the consultant {s} did not start: {s}",
        .{ id, reply.@"error" },
    );
    const started_ns = coordinator.clock.monotonic_ns();
    for (0..CONSULT_ROUNDS_MAX + 1) |round| {
        if (coordinator.stop) |stop| if (stop.load(.acquire)) {
            coordinator.cancel_run(arena, id);
            return coordinator.refuse(
                arena,
                "consult: cancelled, the caller was stopped (consultant {s})",
                .{id},
            );
        };
        // The final wake can carry an answer at the deadline. Read before cancelling.
        if (try consult_end(coordinator.db, arena, id)) |result| return result;
        if (round == CONSULT_ROUNDS_MAX) break;
        if (coordinator.clock.monotonic_ns() - started_ns >= CONSULT_WAIT_NS) break;
        wait_fn(coordinator.control.context, CONSULT_SLICE_MS);
    }
    coordinator.cancel_run(arena, id);
    return coordinator.refuse(arena, "consult: the consultant {s} did not end in time", .{id});
}

/// The longest one bell wait of a sleep: then the mail and the workers are read again.
const SLEEP_SLICE_MS: i64 = 500;
/// The most wakes of one sleep: a ring storm ends it as elapsed.
const SLEEP_WAKES_MAX: u32 = 1 << 16;
/// The longest sender id that the mail check of a sleep reads.
const SLEEP_SENDER_BYTES_MAX = 512;

/// A codemode bash that only sleeps: it waits on the bell of wait_mail and ends at `ms`, at
/// mail for the caller, at the end of one of its workers, or at `stop`. No bell: refused.
fn sleep(
    coordinator: *Coordinator,
    arena: Allocator,
    ms: u32,
    stop: *const std.atomic.Value(bool),
) Allocator.Error!Result {
    const wait_fn = coordinator.control.wait_fn orelse
        return .{ .text = notes_module.SLEEP_REFUSAL, .failed = true };
    const started_ms = coordinator.clock.wall_ms();
    const deadline = started_ms +| ms;
    const live_before = coordinator.sleep_live_children(arena);
    var end: notes_module.SleepEnd = .{ .why = .elapsed };
    for (0..SLEEP_WAKES_MAX) |_| {
        const now = coordinator.clock.wall_ms();
        end.waited_ms = now - started_ms;
        if (stop.load(.acquire)) {
            end.why = .stopped;
            break;
        }
        if (coordinator.sleep_mail_waits()) {
            end.why = .mail;
            break;
        }
        if (coordinator.sleep_live_children(arena) < live_before) {
            end.why = .worker_ended;
            break;
        }
        if (now >= deadline) break;
        wait_fn(coordinator.control.context, @min(deadline - now, SLEEP_SLICE_MS));
    } else end.waited_ms = coordinator.clock.wall_ms() - started_ms;
    return .{ .text = try notes_module.sleep_text(arena, end), .failed = end.why == .stopped };
}

/// A failed read counts no workers: the sleep then ends only at mail, stop or its time.
fn sleep_live_children(coordinator: *Coordinator, arena: Allocator) u32 {
    return status_push.live_children(arena, coordinator.db, coordinator.caller.id) catch |err| {
        std.log.warn("coordination: the workers of a sleep were not counted: {t}", .{err});
        return 0;
    };
}

/// An unread message waits for the caller. A failed read is no mail: the sleep goes on.
fn sleep_mail_waits(coordinator: *Coordinator) bool {
    var buffer: [SLEEP_SENDER_BYTES_MAX]u8 = undefined;
    const me = coordinator.caller.id;
    const sender = db_module.mail_pending(coordinator.db, &buffer, me, "", 0) catch |err|
        switch (err) {
            // The row is there; only its sender is too long to copy.
            error.BadRow => return true,
            else => |other| {
                std.log.warn("coordination: the mail of a sleep was not read: {t}", .{other});
                return false;
            },
        };
    return sender != null;
}

/// Ends child run `id` through the scheduler: a caller stop and a wait limit end a consultant,
/// and a net stop ends the worker of an open operation.
pub fn cancel_run(coordinator: *Coordinator, arena: Allocator, id: []const u8) void {
    const reply = coordinator.control.request(arena, .{
        .kind = .cancel,
        .id = id,
        .cancel_mode = .internal,
    }) catch |err| {
        std.log.warn("coordination: the cancel of run {s} failed: {t}", .{ id, err });
        return;
    };
    if (!reply.ok) std.log.warn(
        "coordination: the cancel of run {s} was refused: {s}",
        .{ id, reply.@"error" },
    );
}

const StartArgs = struct {
    task: []const u8,
    kind: ?[]const u8 = null,
    name: []const u8 = "",
    step: u32 = 0,
    of: []const u8 = "",
    policy: ?std.json.Value = null,
    model: []const u8 = "",
    effort: std.json.Value = .{ .number_string = "" },
    worktree: ?bool = null,
    group: []const u8 = "",
    scout: ?std.json.Value = null,
    scout_skip: ?[]const u8 = null,
    lessons: []const u8 = "",
    metadata: ?std.json.Value = null,
    /// Legacy alias for role ("worker" or "supervisor" -> orchestrator).
    agent: []const u8 = "",
    goal: []const u8 = "",
    accept: ?std.json.Value = null,
    checks: ?std.json.Value = null,
};

const METADATA_VERSION = 1;
const METADATA_BYTES_MAX = 4096;
const METADATA_TAG_BYTES_MAX = 64;
const Declared = struct { role: ?run_module.Role, specialty: run_module.Specialty };

/// The role and specialty a start declares. Null: the metadata is refused (not an object, an
/// unknown key, a version other than 1, a role or specialty that a start may not declare, or
/// more than 4 KiB).
fn start_metadata(arena: Allocator, given: ?std.json.Value) Allocator.Error!?Declared {
    var declared: Declared = .{ .role = null, .specialty = .general };
    const value = given orelse return declared;
    if (value != .object) return null;
    const encoded = try std.json.Stringify.valueAlloc(arena, value, .{});
    if (encoded.len > METADATA_BYTES_MAX) return null;
    const Key = enum { version, role, specialty };
    for (value.object.keys(), value.object.values()) |name, field| {
        const key = std.meta.stringToEnum(Key, name) orelse return null;
        switch (key) {
            .version => if (field != .integer or field.integer != METADATA_VERSION) return null,
            .role => {
                if (field != .string or field.string.len > METADATA_TAG_BYTES_MAX) return null;
                const parsed = run_module.Role.parse_alias(field.string) catch return null;
                switch (parsed) {
                    .worker, .orchestrator => declared.role = parsed,
                    .main, .oracle, .consultant, .reviewer, .specialist => return null,
                }
            },
            .specialty => {
                if (field != .string or field.string.len > METADATA_TAG_BYTES_MAX) return null;
                const Specialty = run_module.Specialty;
                declared.specialty = std.meta.stringToEnum(Specialty, field.string) orelse
                    return null;
                if (declared.specialty == .unknown) return null;
            },
        }
    }
    return declared;
}

pub const WorkerStartOptions = struct {
    skills: std.json.Value = .null,
    strategy: run_module.Strategy = .one_for_all,
    restart: run_module.Restart = .transient,
    priority: i32 = 0,
    /// A repeat of a start with the same request id starts nothing and returns the first
    request_id: []const u8 = "",
    /// Set only by `subagent_start` after `subagent.decode_start` validation.
    subagent_role: ?run_module.SubagentRole = null,
    subagent_specialist: []const u8 = "",
};

/// Worker starts through codemode can leave the run unnamed outside a plan.
pub fn worker_start(
    coordinator: *Coordinator,
    arena: Allocator,
    args_json: []const u8,
    options: WorkerStartOptions,
) Allocator.Error!Result {
    const args = parse(StartArgs, arena, args_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = "worker: the arguments are not JSON", .failed = true },
    };
    return coordinator.start_with_options(arena, args, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Refused => .{ .text = coordinator.last_refusal, .failed = true },
        else => .{ .text = try arena.print("worker start failed: {t}", .{err}), .failed = true },
    };
}

fn new_id(coordinator: *Coordinator, buffer: *[19]u8) []const u8 {
    coordinator.counter += 1;
    var hasher: std.hash.Wyhash = .init(coordinator.seed);
    hasher.update(std.mem.asBytes(&coordinator.counter));
    const now = coordinator.clock.wall_ms();
    hasher.update(std.mem.asBytes(&now));
    hasher.update(coordinator.caller.id);
    return run_module.new_id(buffer, hasher.final());
}

pub const EFFORT_ERROR = "worker: effort must be adaptive, off, low, medium, high or xhigh";
pub const KIND_ERROR = "worker: kind must be one of: " ++ run_module.TaskKind.NAMES;
pub const AGENT_ERROR = "worker: agent must be worker or supervisor";
const Thinking = @import("../agent/thinking.zig").Level;
const RouteThinking = enum(u8) { unset = 255, _ };

/// The client sends a JSON object of routes. All routes have the same thinking setting; the
/// reviewer route's model picks the risk reviewer's model.
pub fn workers_routes(
    coordinator: *Coordinator,
    arena: Allocator,
    routes: []const u8,
) Allocator.Error!void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, routes, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return;
    };
    if (parsed != .object) return;
    if (parsed.object.get("reviewer")) |route| if (route == .object) {
        if (route.object.get("model")) |model| if (model == .string) {
            coordinator.reviewer_route = try arena.dupe(u8, model.string);
        };
    };
    const selected: RouteThinking = for (parsed.object.values()) |route| {
        if (route != .object) continue;
        const value = route.object.get("thinking") orelse continue;
        if (value != .string) continue;
        if (Thinking.parse(value.string)) |level| break @fromBackingInt(@backingInt(level));
    } else .unset;
    coordinator.workers_thinking.store(selected, .release);
}

fn start_effort(value: std.json.Value) error{BadEffort}!?Thinking {
    switch (value) {
        .number_string => |number| if (number.len == 0) return null,
        .string => |text| if (Thinking.parse(text)) |level| return level,
        .null, .bool, .integer, .float, .array, .object => {},
    }
    return error.BadEffort;
}

fn start_kind(value: ?[]const u8) error{BadKind}!?run_module.TaskKind {
    const raw = value orelse return null;
    return run_module.TaskKind.parse(raw) catch return error.BadKind;
}

const LegacyAgentAlias = enum { worker, supervisor };

fn start_agent(value: []const u8) error{BadAgent}!?run_module.Role {
    if (value.len == 0) return null;
    const alias = std.meta.stringToEnum(LegacyAgentAlias, value) orelse return error.BadAgent;
    return switch (alias) {
        .worker => .worker,
        .supervisor => .orchestrator,
    };
}

fn resolve_role(
    subagent_role: ?run_module.SubagentRole,
    explicit_agent: ?run_module.Role,
    declared_role: ?run_module.Role,
    of: []const u8,
    explicit_kind: ?run_module.TaskKind,
    step_kind: ?run_module.TaskKind,
) error{OfRequiresReviewer}!run_module.Role {
    if (subagent_role) |sr| {
        const r = sr.to_role();
        if (of.len != 0 and r != .reviewer) return error.OfRequiresReviewer;
        return r;
    }
    if (of.len != 0) {
        // As on main, of= with agent or role worker is a review of that run.
        if (explicit_agent) |r| switch (r) {
            .reviewer, .worker => {},
            else => return error.OfRequiresReviewer,
        };
        if (declared_role) |r| switch (r) {
            .reviewer, .worker => {},
            else => return error.OfRequiresReviewer,
        };
        return .reviewer;
    }
    if (explicit_kind == .review or explicit_kind == .eval or
        step_kind == .review or step_kind == .eval)
    {
        if (explicit_agent) |r| if (r != .worker) return error.OfRequiresReviewer;
        if (declared_role) |r| if (r != .worker) return error.OfRequiresReviewer;
        return .reviewer;
    }
    if (declared_role) |r| {
        if (r != .worker) return r;
    }
    if (explicit_agent) |r| {
        if (r != .worker) return r;
    }
    return declared_role orelse explicit_agent orelse .worker;
}

fn resolve_task_kind(
    explicit: ?run_module.TaskKind,
    step_kind: ?run_module.TaskKind,
    role: run_module.Role,
    specialty: run_module.Specialty,
    worktree: ?bool,
) run_module.TaskKind {
    if (explicit) |kind| return kind;
    if (step_kind) |kind| return kind;
    if (role == .reviewer or specialty == .review) return .review;
    if (worktree == false or specialty == .exploration) return .investigate;
    return .code;
}

fn start(coordinator: *Coordinator, arena: Allocator, args: StartArgs) CallError!Result {
    return coordinator.start_with_options(arena, args, null);
}

fn subagent_start(
    coordinator: *Coordinator,
    arena: Allocator,
    fixed_role: ?run_module.SubagentRole,
    args_json: []const u8,
) CallError!Result {
    return switch (try subagent.decode_start(arena, fixed_role, null, args_json)) {
        .refused => |why| .{ .text = why, .failed = true },
        .ok => |dec| coordinator.start_with_options(
            arena,
            try parse(StartArgs, arena, dec.payload_json),
            .{ .subagent_role = dec.role, .subagent_specialist = dec.specialist },
        ),
    };
}

fn blank_task(task: []const u8) bool {
    const view = std.unicode.Utf8View.init(task) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |rune| switch (rune) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a => {},
        0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {},
        else => return false,
    };
    return true;
}

/// A skills field names only skills the user selected. The new worker inherits every selected
/// skill, dormant (`SkillSession.inherited`), so the named ones reach it with the others.
pub fn skill_names_problem(
    coordinator: *Coordinator,
    arena: Allocator,
    skills: std.json.Value,
) Allocator.Error!?[]const u8 {
    const shape = "skills must be an array of skill names";
    if (skills != .array) return shape;
    if (skills.array.items.len > planner.STEP_SKILLS_MAX) {
        return try arena.print("skills: at most {d} names", .{planner.STEP_SKILLS_MAX});
    }
    for (skills.array.items) |item| {
        if (item != .string) return shape;
        const problem = try coordinator.skill_name_problem(arena, item.string);
        if (problem) |text| return text;
    }
    return null;
}

fn start_with_options(
    coordinator: *Coordinator,
    arena: Allocator,
    args: StartArgs,
    options: ?WorkerStartOptions,
) CallError!Result {
    const explicit = start_effort(args.effort) catch return .{
        .text = EFFORT_ERROR,
        .failed = true,
    };
    const explicit_kind = start_kind(args.kind) catch return .{
        .text = KIND_ERROR,
        .failed = true,
    };
    const explicit_agent = start_agent(args.agent) catch return .{
        .text = AGENT_ERROR,
        .failed = true,
    };
    const declared = try start_metadata(arena, args.metadata) orelse return .{
        .text = "worker: bad worker metadata or JSON",
        .failed = true,
    };
    if (coordinator.caller.role == .consultant) return coordinator.refuse(
        arena,
        "worker start: a consultant starts and commands no workers",
        .{},
    );
    if (options != null and coordinator.caller.role == .oracle) return coordinator.refuse(
        arena,
        "worker start: an oracle only answers the workers' calls; the main session starts workers",
        .{},
    );
    const request_id = if (options) |extra| extra.request_id else "";
    var request_buffer: [19]u8 = undefined;
    var request_run: []const u8 = "";
    if (request_id.len > 0) {
        if (!db_module.request_id_valid(request_id))
            return coordinator.refuse(arena, "worker start: bad request id", .{});
        request_run = run_module.request_run_id(
            &request_buffer,
            coordinator.caller.id,
            request_id,
        );
        // The run row is the record of the first start: a repeat starts nothing.
        if (try db_module.run_get(coordinator.db, arena, request_run)) |first| {
            // The row keeps no name source: a repeat gives no rename line.
            return started_result(arena, &first, false, args);
        }
    }
    try coordinator.may_start(arena);
    if (explicit_kind != .eval and blank_task(args.task))
        return coordinator.refuse(arena, "worker start: the task is empty", .{});
    if (options != null) if (args.scout) |given| {
        if (given != .array or given.array.items.len == 0 or given.array.items.len > 4)
            return .{ .text = "worker: scout must contain 1..4 selected slices", .failed = true };
    };
    // A name never refuses a start: an unusable one gives way to the step title or the task.
    var name = try worker_name.standard(arena, args.name) orelse "";
    var step_kind: ?run_module.TaskKind = null;
    if (args.step != 0) {
        const message = try coordinator.check_start_step(arena, args.step, &name, &step_kind);
        if (message) |why| return coordinator.refuse(arena, "worker: not started: {s}", .{why});
    }
    const sub_role = if (options) |extra| extra.subagent_role else null;
    const role = resolve_role(
        sub_role,
        explicit_agent,
        declared.role,
        args.of,
        explicit_kind,
        step_kind,
    ) catch return coordinator.refuse(
        arena,
        "worker start: of= requires role reviewer",
        .{},
    );
    const task_kind = resolve_task_kind(
        explicit_kind,
        step_kind,
        role,
        declared.specialty,
        args.worktree,
    );
    const is_eval = task_kind == .eval;
    const is_review = role == .reviewer or task_kind == .review or is_eval;
    if (is_eval and args.of.len == 0) {
        return coordinator.refuse(arena, "worker start: eval requires of=<run id>", .{});
    }
    const target: ?Run = if (args.of.len != 0)
        try db_module.run_get(coordinator.db, arena, args.of)
    else
        null;
    if (args.of.len != 0) {
        if (target == null) {
            if (is_review) return coordinator.refuse(
                arena,
                "worker start: of={s} was not found",
                .{args.of},
            );
        } else if (!try coordinator.of_in_caller_tree(arena, args.of)) {
            return coordinator.refuse(
                arena,
                "worker start: of={s} is not in the caller's session",
                .{args.of},
            );
        }
    }
    const run_cwd: []const u8 = if (is_review) review_cwd: {
        if (target) |of| {
            const of_tree = if (of.wt_path.len > 0) of.wt_path else of.cwd;
            if (of_tree.len > 0) {
                if (!try coordinator.of_tree_allowed(arena, of_tree)) {
                    return coordinator.refuse(
                        arena,
                        "worker start: of={s} tree is outside the caller's project",
                        .{args.of},
                    );
                }
                break :review_cwd of_tree;
            }
        }
        break :review_cwd coordinator.caller.cwd;
    } else coordinator.caller.cwd;
    const scout_text: []const u8 = if (is_eval) "" else blk: {
        const scout = try start_scout.prepare_with(
            arena,
            coordinator.scout,
            args.scout,
            args.scout_skip,
            args.task,
            .{
                .root = if (is_review) run_cwd else null,
                .skip_policy = if (is_review) .allow_named_source else .refuse_named_source,
            },
        );
        if (scout.failed) return coordinator.refuse(arena, "worker: {s}", .{scout.text});
        break :blk scout.text;
    };
    const eval_accept: ?[]const []const u8 = if (is_eval and args.accept != null)
        switch (try eval_string_list(arena, args.accept.?, "accept")) {
            .items => |items| items,
            .why => |why| return coordinator.refuse(arena, "worker start: {s}", .{why}),
        }
    else
        null;
    const eval_checks: []const []const u8 = if (is_eval and args.checks != null)
        switch (try eval_string_list(arena, args.checks.?, "checks")) {
            .items => |items| items,
            .why => |why| return coordinator.refuse(arena, "worker start: {s}", .{why}),
        }
    else
        &.{};
    const name_source = if (!blank_task(args.task))
        args.task
    else if (!blank_task(args.goal))
        args.goal
    else if (target) |of|
        of.task
    else
        "eval";
    const named = try worker_name.resolve(arena, name, name_source);
    // The start's own policy: an object, or a string that holds one; any other value is none.
    const policy_text = if (args.policy) |value| switch (value) {
        .object => try std.json.Stringify.valueAlloc(arena, value, .{}),
        .string => |text| text,
        else => "",
    } else "";
    var chain_diagnostics: policy_layers.ChainDiagnostics = .{};
    const chain = coordinator.worker_chain(arena, policy_text, &chain_diagnostics) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.OwnPolicy => return coordinator.refuse(
                arena,
                "worker start: policy: {s}",
                .{chain_diagnostics.why},
            ),
        };
    if (options) |extra| if (extra.skills != .null) {
        if (try coordinator.skill_names_problem(arena, extra.skills)) |why|
            return coordinator.refuse(arena, "worker start: {s}", .{why});
    };
    const explicit_model = std.mem.trim(u8, args.model, " \t\r\n");
    if (explicit_model.len > 0 and !requests.valid_model(explicit_model)) {
        return coordinator.refuse(
            arena,
            "worker start: model: {s} is not provider/id",
            .{try link.quote_alloc(arena, args.model)},
        );
    }
    const check_base = if (is_review) false else (args.worktree orelse (args.of.len == 0));
    const base = if (check_base) try coordinator.worktree_base(arena) else null;
    var buffer: [19]u8 = undefined;
    const id = if (request_run.len > 0) request_run else coordinator.new_id(&buffer);
    const route = coordinator.workers_thinking.load(.acquire);
    const thinking: Thinking = explicit orelse if (route != .unset)
        @as(Thinking, @fromBackingInt(@backingInt(route)))
    else if (task_kind == .review or is_eval)
        .high
    else
        .medium;
    const inherited = if (coordinator.skills) |skills| try skills.inherited(arena) else "";
    const step_plan = if (args.step != 0) coordinator.caller.plan else 0;
    const task = if (is_eval)
        try coordinator.eval_task(arena, target.?, run_cwd, args, eval_accept, eval_checks)
    else if (args.of.len != 0)
        try coordinator.reviewer_task(
            arena,
            args.task,
            if (target) |of| of.plan else 0,
            if (target) |of| of.step else 0,
            step_plan,
            args.step,
        )
    else if (args.step != 0)
        try coordinator.step_task(arena, args.task, id, step_plan, args.step, task_kind)
    else
        args.task;
    const run: Run = .{
        .id = id,
        .parent = coordinator.caller.id,
        .name = named.text,
        .cwd = run_cwd,
        .task = task,
        .lessons = args.lessons,
        .scout_seed = scout_text,
        .model = try coordinator.control.start_model(arena, explicit_model),
        .thinking = @import("run.zig").Thinking.from(thinking),
        .thinking_from = if (explicit != null) .worker_start else .workers,
        .skills = inherited,
        .policy = chain,
        .worktree = if (is_review) false else (args.worktree orelse (base != null)),
        .worktree_base = base orelse "",
        .group = args.group,
        .strategy = if (options) |extra| extra.strategy else .one_for_all,
        .restart = if (options) |extra| extra.restart else .transient,
        .priority = if (options) |extra| extra.priority else 0,
        .of = args.of,
        .kind = task_kind,
        .role = role,
        .specialist = if (options) |extra| extra.subagent_specialist else "",
        .specialty = declared.specialty,
        .plan = step_plan,
        .step = args.step,
        .created_ms = coordinator.clock.wall_ms(),
    };
    const reply = try coordinator.control.request(arena, .{ .kind = .start, .run = run });
    if (!reply.ok) return coordinator.refuse(arena, "start refused: {s}", .{reply.@"error"});
    if (args.step != 0 and coordinator.caller.plan != 0) {
        _ = try planner.set_step(
            coordinator.planner_db,
            arena,
            coordinator.caller.plan,
            args.step,
            .{ .state = .active, .who = id },
            coordinator.clock.wall_ms(),
        );
    }
    return started_result(arena, &run, named.source == .fallback, args);
}

/// The task of a worker started for step `n` of plan `plan_id`: its own task, the done contract,
/// the outline of its step with the linked steps, and the step's criteria and notes. The task
/// as given when there is no such plan or step.
const EvalStringList = union(enum) { items: []const []const u8, why: []const u8 };

fn eval_string_list(
    arena: Allocator,
    value: std.json.Value,
    field: []const u8,
) Allocator.Error!EvalStringList {
    if (value != .array) return .{ .why = try arena.print(
        "{s} must be a list of strings",
        .{field},
    ) };
    if (value.array.items.len > result_module.LIST_MAX) return .{ .why = try arena.print(
        "{s} has {d} items; at most {d}",
        .{ field, value.array.items.len, result_module.LIST_MAX },
    ) };
    var out: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| {
        if (item != .string) return .{ .why = try arena.print(
            "{s} must be a list of strings",
            .{field},
        ) };
        const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
        if (trimmed.len > 0) try out.append(arena, trimmed);
    }
    return .{ .items = out.items };
}

fn is_accept_heading(line: []const u8) ?[]const u8 {
    var s = std.mem.trim(u8, line, " \t\r");
    while (s.len > 0 and s[0] == '#') s = std.mem.trimStart(u8, s[1..], " \t");
    const prefixes = [_][]const u8{
        "acceptance criteria:",
        "acceptance:",
        "accept:",
    };
    for (prefixes) |prefix| {
        if (s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix)) {
            return std.mem.trim(u8, s[prefix.len..], " \t");
        }
    }
    return null;
}

fn strip_list_marker(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len >= 2 and (trimmed[0] == '-' or trimmed[0] == '*') and trimmed[1] == ' ') {
        const rest = std.mem.trim(u8, trimmed[2..], " \t");
        return if (rest.len > 0) rest else null;
    }
    var i: usize = 0;
    while (i < trimmed.len and std.ascii.isDigit(trimmed[i])) i += 1;
    if (i > 0 and i + 1 < trimmed.len and (trimmed[i] == '.' or trimmed[i] == ')') and
        trimmed[i + 1] == ' ')
    {
        const rest = std.mem.trim(u8, trimmed[i + 2 ..], " \t");
        return if (rest.len > 0) rest else null;
    }
    return null;
}

fn extract_accept_lines(arena: Allocator, brief: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var in_section = false;
    var lines = std.mem.splitScalar(u8, brief, '\n');
    while (lines.next()) |raw| {
        if (out.items.len >= result_module.LIST_MAX) break;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (is_accept_heading(line)) |inline_text| {
            in_section = true;
            if (inline_text.len > 0) try out.append(arena, inline_text);
            continue;
        }
        if (!in_section) continue;
        if (line.len == 0) {
            if (out.items.len > 0) in_section = false;
            continue;
        }
        if (strip_list_marker(line)) |item| {
            try out.append(arena, item);
        } else {
            in_section = false;
        }
    }
    return out.items;
}

fn eval_task(
    coordinator: *Coordinator,
    arena: Allocator,
    of: Run,
    run_cwd: []const u8,
    args: StartArgs,
    explicit_accept: ?[]const []const u8,
    checks: []const []const u8,
) CallError![]const u8 {
    const goal = blk: {
        const g = std.mem.trim(u8, args.goal, " \t\r\n");
        if (g.len > 0) break :blk g;
        break :blk std.mem.trim(u8, of.task, " \t\r\n");
    };
    const accept_list: []const []const u8 = if (explicit_accept) |items|
        items
    else blk: {
        if (of.plan != 0 and of.step >= 1) {
            if (try planner.load(coordinator.planner_db, arena, of.plan)) |plan_row| {
                if (of.step <= plan_row.steps.len and
                    plan_row.steps[of.step - 1].criteria.len > 0)
                {
                    const crits = plan_row.steps[of.step - 1].criteria;
                    const count = @min(crits.len, result_module.LIST_MAX);
                    const list = try arena.alloc([]const u8, count);
                    for (crits[0..count], 0..) |c, i| list[i] = c.text;
                    break :blk list;
                }
            }
        }
        break :blk try extract_accept_lines(arena, of.task);
    };
    const facts: ?git_facts.GitFacts = if (coordinator.io) |io|
        try git_facts.read(arena, io, run_cwd)
    else
        null;
    const branch = if (of.wt_branch.len > 0)
        of.wt_branch
    else if (facts) |f| f.branch else "";
    const tip = if (of.wt_tip.len > 0)
        of.wt_tip
    else if (facts) |f| f.head else "";
    const base = if (of.wt_base.len > 0)
        of.wt_base
    else if (facts) |f| f.base else "";

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (!blank_task(args.task)) {
        w.print("{s}\n\n", .{std.mem.trim(u8, args.task, " \t\r\n")}) catch
            return error.OutOfMemory;
    }
    w.print("Evaluate run {s} (kind: {t}).\n", .{ of.id, of.kind }) catch
        return error.OutOfMemory;
    w.print("Goal: {s}\n", .{goal}) catch return error.OutOfMemory;
    w.print(
        "Branch: {s} | Tip: {s} | Base: {s}\n",
        .{
            if (branch.len > 0) branch else "unknown",
            if (tip.len > 0) tip else "unknown",
            if (base.len > 0) base else "unknown",
        },
    ) catch return error.OutOfMemory;
    if (facts) |f| {
        if (f.diff_files) |files| {
            w.print(
                "Diff stat: {d} files, +{d} -{d}\n",
                .{ files, f.diff_add orelse 0, f.diff_del orelse 0 },
            ) catch return error.OutOfMemory;
        } else {
            w.writeAll("Diff stat: unavailable\n") catch return error.OutOfMemory;
        }
    } else {
        w.writeAll("Diff stat: unavailable\n") catch return error.OutOfMemory;
    }
    if (try db_module.result_get(coordinator.db, arena, &of)) |raw_res| {
        if (decode_target_result(arena, of.kind, raw_res)) |decoded_json| {
            w.print("Target result ({t}): {s}\n", .{ of.kind, decoded_json }) catch
                return error.OutOfMemory;
        } else {
            w.writeAll("Target result: unreadable\n") catch return error.OutOfMemory;
        }
    } else {
        w.writeAll("Target result: none\n") catch return error.OutOfMemory;
    }
    if (accept_list.len > 0) {
        w.writeAll("\nAcceptance criteria:\n") catch return error.OutOfMemory;
        for (accept_list, 1..) |item, k| {
            w.print("{d}. {s}\n", .{ k, item }) catch return error.OutOfMemory;
        }
    } else {
        w.writeAll("\nAcceptance criteria: none\n") catch return error.OutOfMemory;
    }
    if (checks.len > 0) {
        w.writeAll("\nChecks to run:\n") catch return error.OutOfMemory;
        for (checks) |cmd| {
            w.print("- {s}\n", .{cmd}) catch return error.OutOfMemory;
        }
    }
    w.print(
        "\nEnd your evaluation with {s} in codemode.\n",
        .{result_module.step_done_hint(.eval)},
    ) catch return error.OutOfMemory;
    return out.written();
}

fn decode_target_result(
    arena: Allocator,
    default_kind: run_module.TaskKind,
    data_json: []const u8,
) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        data_json,
        .{},
    ) catch return null;
    if (parsed != .object) return null;
    const member = parsed.object.get("result") orelse return null;
    const kind = blk: {
        if (parsed.object.get("kind")) |k| {
            if (k == .string) {
                break :blk run_module.TaskKind.parse(k.string) catch default_kind;
            }
        }
        break :blk default_kind;
    };
    const member_json = std.json.Stringify.valueAlloc(arena, member, .{}) catch return null;
    const typed = result_module.decode(arena, kind, member_json) catch return null;
    return result_module.encode(arena, typed) catch null;
}

fn step_task(
    coordinator: *Coordinator,
    arena: Allocator,
    task: []const u8,
    id: []const u8,
    plan_id: i64,
    n: u32,
    kind: run_module.TaskKind,
) CallError![]const u8 {
    const current = (try planner.load(coordinator.planner_db, arena, plan_id)) orelse return task;
    if (n < 1 or n > current.steps.len) return task;
    // The start gives the step to this run: the outline shows it as the worker finds it.
    const step = &current.steps[n - 1];
    step.state = .active;
    step.who = id;
    var out: std.Io.Writer.Allocating = .init(arena);
    const done_rule = if (step.criteria.len > 0)
        " (its criteria: after another agent checked them)"
    else
        " when your work and its checks pass (no criteria: no other agent's check is needed)";
    const done_hint = result_module.step_done_hint(kind);
    out.writer.print("{s}\n\nYou work on step {d} of plan P{d}. End your work with " ++
        "{s} in codemode (status=\"blocked\" with the reason when " ++
        "you cannot go on); the plan's owner closes the step with close{{step={d}}}{s}. Your " ++
        "final answer becomes the step's report: say what you did, the files and the gate " ++
        "there. Ask the worker of a step yours uses with msg{{to=...}}; plan{{plan={d}}} shows " ++
        "the plan.\n", .{ task, n, plan_id, done_hint, n, done_rule, plan_id }) catch
        return error.OutOfMemory;
    planner.write_outline_of(&out.writer, current, n) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    planner.write_step_delivery(&out.writer, step.*) catch return error.OutOfMemory;
    return out.written();
}

fn of_in_caller_tree(
    coordinator: *Coordinator,
    arena: Allocator,
    id: []const u8,
) db_module.Error!bool {
    if (coordinator.caller.session.len > 0) {
        if (try db_module.run_session(coordinator.db, arena, id)) |session| {
            if (session.len > 0 and std.mem.eql(u8, session, coordinator.caller.session)) {
                return true;
            }
        }
    }
    var current: []const u8 = id;
    for (0..db_module.HOPS_MAX) |_| {
        const parent = (try db_module.run_parent(
            coordinator.db,
            arena,
            current,
        )) orelse return false;
        if (parent.len == 0) return false;
        if (std.mem.eql(u8, parent, coordinator.caller.id)) return true;
        current = parent;
    }
    return false;
}

fn of_tree_allowed(
    coordinator: *Coordinator,
    arena: Allocator,
    tree: []const u8,
) Allocator.Error!bool {
    const clean = try normalize_tree(arena, coordinator.io, tree);
    const project_base = if (coordinator.root.len > 0)
        coordinator.root
    else
        coordinator.caller.cwd;
    if (project_base.len > 0) {
        const wt_raw = try std.fs.path.join(
            arena,
            &.{ project_base, ".ymir", "local", "worktrees" },
        );
        const wt_root = try normalize_tree(arena, coordinator.io, wt_raw);
        if (paths.is_inside(.native, clean, wt_root)) return true;
    }
    if (coordinator.caller.cwd.len > 0) {
        const caller_root = try normalize_tree(arena, coordinator.io, coordinator.caller.cwd);
        if (paths.is_inside(.native, clean, caller_root)) return true;
    }
    return false;
}

fn normalize_tree(arena: Allocator, io: ?std.Io, raw: []const u8) Allocator.Error![]const u8 {
    if (io) |real_io| {
        if (paths.real_path(arena, real_io, raw)) |resolved|
            return resolved
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    return std.fs.path.resolve(arena, &.{raw});
}

/// The task of a reviewer: its own task, the criteria and notes of the step it reviews (the
/// target's step while that plan is open, else the step it reviews for) and the review call
/// with the step its verdict goes to (`for_plan`/`for_step` when the caller gave a step, else
/// the target's). A review on no plan step gets the call that puts the verdict on its run.
fn reviewer_task(
    coordinator: *Coordinator,
    arena: Allocator,
    task: []const u8,
    target_plan: i64,
    target_step: u32,
    for_plan: i64,
    for_step: u32,
) CallError![]const u8 {
    const verdict_plan = if (for_step >= 1) for_plan else target_plan;
    const verdict_step = if (for_step >= 1) for_step else target_step;
    if (verdict_plan == 0 or verdict_step < 1) return arena.print("{s}\n\nWhat you review is " ++
        "on no plan step. Record your verdict on your run in codemode: review{{verdict=" ++
        "\"approve\",text=\"all checks passed\"}} — or verdict=\"changes\" with what failed " ++
        "(no plan or step).", .{task});
    var shown_plan = target_plan;
    const shown = shown: {
        if (try planner.load(coordinator.planner_db, arena, target_plan)) |of| {
            if (of.state == .open and target_step >= 1 and target_step <= of.steps.len)
                break :shown of.steps[target_step - 1];
        }
        shown_plan = verdict_plan;
        const current = (try planner.load(coordinator.planner_db, arena, verdict_plan)) orelse
            return task;
        if (verdict_step > current.steps.len) return task;
        break :shown current.steps[verdict_step - 1];
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.print("{s}\n\nReview P{d} step {d}", .{ task, shown_plan, shown.n }) catch
        return error.OutOfMemory;
    if (shown_plan != verdict_plan or shown.n != verdict_step) {
        out.writer.print(" for P{d} step {d}", .{ verdict_plan, verdict_step }) catch
            return error.OutOfMemory;
    }
    out.writer.writeAll(":\n") catch return error.OutOfMemory;
    planner.write_step_delivery(&out.writer, shown) catch return error.OutOfMemory;
    out.writer.print("\nRecord your verdict in codemode: review{{plan={d},step={d}," ++
        "verdict=\"approve\",text=\"all checks passed\"}} — or verdict=\"changes\" with what " ++
        "failed. If the step has acceptance criteria, also write checks={{{{n,pass,note}}}} " ++
        "with tools.plan{{action=\"step\",plan={d},step={d},checks=...}}. An approve does not " ++
        "close the step: its owner closes it.", .{
        verdict_plan, verdict_step, verdict_plan, verdict_step,
    }) catch return error.OutOfMemory;
    return out.written();
}

/// The result of a start of run `id`; a repeat of a request id gives it again from the row.
fn started_result(
    arena: Allocator,
    run: *const Run,
    unnamed: bool,
    args: StartArgs,
) Allocator.Error!Result {
    const id = run.id;
    const tree = if (run.worktree)
        try arena.print("in its own git worktree (branch ymir/{s}; status shows its path)", .{id})
    else
        try arena.print("in {s}, with no worktree of its own", .{run.cwd});
    const note = if (args.scout_skip) |reason|
        try arena.print(" Scout skipped: {s}.", .{try link.quote_alloc(arena, reason)})
    else if (args.scout == null)
        // A start with neither field passes only with a recipe from its task's names.
        " Scout derived from the files the task names."
    else
        "";
    // A fallback name: one later call renames the worker.
    const rename = if (unnamed)
        try arena.print("\nIt needs a name: worker{{id=\"{s}\", name=\"...\"}} renames it.", .{id})
    else
        "";
    const role_tag = if (run.role.is_subagent())
        try arena.print("subagent, {t}", .{run.role})
    else
        @tagName(run.role);
    return .{
        .text = try arena.print(
            "Started {s} ({s}) {s}. You get a message when it ends; keep working meanwhile.{s}{s}",
            .{ id, role_tag, tree, note, rename },
        ),
        .details_json = try arena.print("{{\"run\":\"{s}\",\"role\":\"{t}\"}}", .{ id, run.role }),
    };
}

fn check_start_step(
    coordinator: *Coordinator,
    arena: Allocator,
    n: u32,
    name: *[]const u8,
    kind: *?run_module.TaskKind,
) planner.Error!?[]const u8 {
    const plan_id = coordinator.caller.plan;
    const current = (try planner.load(coordinator.planner_db, arena, plan_id)) orelse {
        return "no open plan: the step was not given to it";
    };
    if (current.state != .open) return "the plan is not open";
    if (n > current.steps.len) return "there is no such step";
    const step = current.steps[n - 1];
    if (planner.ended(step.state)) return "the step already ended";
    const waiting = current.waits_for(n);
    if (waiting != 0) {
        var response: std.ArrayList(u8) = .empty;
        try response.print(arena, "step {d} needs step [", .{n});
        var separator: []const u8 = "";
        for (step.needs) |need| {
            if (waiting & (@as(u32, 1) << @intCast(need)) == 0) continue;
            try response.print(arena, "{s}{d}", .{ separator, need });
            separator = ", ";
        }
        try response.appendSlice(arena, "] to end first");
        return response.items;
    }
    if (name.*.len == 0) name.* = step.title;
    kind.* = step.kind;
    return null;
}

pub fn worktree_base(
    coordinator: *Coordinator,
    arena: Allocator,
) Allocator.Error!?[]const u8 {
    const io = coordinator.io orelse return null;
    const output = (try git(
        arena,
        io,
        coordinator.caller.cwd,
        &.{ "rev-parse", "--verify", "HEAD^{commit}" },
    )) orelse return null;
    const hash = std.mem.trim(u8, output, "\r\n");
    if (hash.len != 40 and hash.len != 64) return null;
    for (hash) |byte| if (!std.ascii.isHex(byte)) return null;
    return hash;
}

const StepArg = struct {
    title: []const u8,
    kind: ?[]const u8 = null,
    summary: []const u8 = "",
    who: []const u8 = "",
    design: bool = false,
    accept: []const []const u8 = &.{},
    needs: []const u32 = &.{},
    uses: []const u32 = &.{},
    task: ?[]const u8 = null,
    name: []const u8 = "",
    model: []const u8 = "",
    effort: ?std.json.Value = null,
    scout: ?std.json.Value = null,
    scout_skip: ?[]const u8 = null,
    policy: ?std.json.Value = null,
    skills: []const []const u8 = &.{},
};

pub const PlanStart = struct {
    step: u32,
    run: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

const PlanArgs = struct {
    const Action = enum { create, step, entry, decide, show, list, drop, continuation };

    action: ?Action = null,
    title: []const u8 = "",
    summary: []const u8 = "",
    steps: []const std.json.Value = &.{},
    step: u32 = 0,
    state: []const u8 = "",
    brief: []const u8 = "",
    plan: i64 = 0,
    kind: ?planner.EntryKind = null,
    verdict: planner.Verdict = .none,
    text: []const u8 = "",
    who: []const u8 = "",
    needs: ?[]const i64 = null,
    uses: ?[]const i64 = null,
    accept: ?[]const []const u8 = null,
    notes: ?[]const u8 = null,
    skills: ?[]const []const u8 = null,
    decision: ?i64 = null,
    what: []const u8 = "",
    why: []const u8 = "",
    evidence: []const u8 = "",
    result: []const u8 = "",
    all: bool = false,
    after: i64 = 0,
};

/// Why a skills field cannot name `raw`: no skill has the name, or the user did not select it.
/// Plan and worker metadata never select a skill.
pub fn skill_name_problem(
    coordinator: *Coordinator,
    arena: Allocator,
    raw: []const u8,
) Allocator.Error!?[]const u8 {
    const session = coordinator.skills orelse return try arena.print(
        "no skill {s}. Close names: none installed",
        .{try link.quote_alloc(arena, raw)},
    );
    return session.name_problem(arena, raw);
}

/// A step's skills: at most STEP_SKILLS_MAX names the user selected; trimmed, repeats dropped.
fn step_skills(
    coordinator: *Coordinator,
    arena: Allocator,
    names: []const []const u8,
) CallError![]const []const u8 {
    if (names.len > planner.STEP_SKILLS_MAX) return coordinator.refuse(
        arena,
        "plan: skills: at most {d} names",
        .{planner.STEP_SKILLS_MAX},
    );
    var kept: std.ArrayList([]const u8) = .empty;
    next: for (names) |raw| {
        if (try coordinator.skill_name_problem(arena, raw)) |problem| {
            return coordinator.refuse(arena, "plan: {s}", .{problem});
        }
        const name = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
        for (kept.items) |known| if (std.mem.eql(u8, known, name)) continue :next;
        try kept.append(arena, name);
    }
    return kept.items;
}

/// Why no plan with `title` and `steps` is made, with the limit and what to do; null when the
/// planner decides.
fn plan_create_refusal(
    arena: Allocator,
    title: []const u8,
    steps: []const planner.StepIn,
) Allocator.Error!?[]const u8 {
    if (std.mem.trim(u8, title, " \t\r\n").len == 0) return "plan create needs a title.";
    const count = planner.expanded_count(steps);
    if (count > planner.PLAN_STEPS_MAX) return try arena.print(
        "plan create: {d} steps (design steps count), the most a plan has is {d}: a plan is " ++
            "one delivery. Split the work into plans of at most {d} steps, or merge steps. " ++
            "No plan was made and none was replaced.",
        .{ count, planner.PLAN_STEPS_MAX, planner.PLAN_STEPS_MAX },
    );
    for (steps, 1..) |step, n| {
        if (step.accept.len > planner.CRITERIA_MAX) return try arena.print(
            "plan create: step {d} has {d} accept criteria, at most {d}. No plan was made.",
            .{ n, step.accept.len, planner.CRITERIA_MAX },
        );
    }
    return null;
}

fn plan(coordinator: *Coordinator, arena: Allocator, args: PlanArgs) CallError!Result {
    if (args.action == .create and args.steps.len == 0) {
        return coordinator.refuse(
            arena,
            "plan create needs at least one step (steps={{\"...\"}} or {{{{title=\"...\"}}}}).",
            .{},
        );
    }
    const now = coordinator.clock.wall_ms();
    if (args.steps.len != 0) {
        try coordinator.may_start(arena);
        const steps = try arena.alloc(planner.StepIn, args.steps.len);
        const inputs = try arena.alloc(StepArg, args.steps.len);
        for (args.steps, inputs, steps, 1..) |input, *in, *out, step_n| {
            in.* = switch (input) {
                .string => |title| .{ .title = title },
                .object => try std.json.parseFromValueLeaky(StepArg, arena, input, .{
                    .ignore_unknown_fields = true,
                }),
                else => return coordinator.refuse(arena, "plan: give a string or step object", .{}),
            };
            const parsed_kind = start_kind(in.kind) catch return coordinator.refuse(
                arena,
                "plan: step {d} kind must be one of: " ++ run_module.TaskKind.NAMES,
                .{step_n},
            );
            out.* = .{
                .title = in.title,
                .summary = in.summary,
                .who = in.who,
                .accept = in.accept,
                .needs = in.needs,
                .uses = in.uses,
                .skills = try std.mem.join(arena, "\n", try coordinator.step_skills(
                    arena,
                    in.skills,
                )),
                .design = in.design,
                .kind = parsed_kind,
            };
        }
        if (try plan_create_refusal(arena, args.title, steps)) |why| {
            return coordinator.refuse(arena, "{s}", .{why});
        }
        var others: planner.Others = .{ .arena = arena };
        const id = switch (try planner.create_noting(
            coordinator.planner_db,
            coordinator.caller.cwd,
            coordinator.caller.session,
            args.title,
            args.summary,
            steps,
            now,
            &others,
        )) {
            .ok => |id| id,
            .refused => |why| return coordinator.refuse(arena, "plan refused: {t}", .{why}),
        };
        coordinator.caller.plan = id;
        return coordinator.start_steps(arena, id, inputs, others);
    }
    const id = if (args.plan > 0) args.plan else coordinator.caller.plan;
    switch (args.action orelse .show) {
        .entry => {
            const kind = args.kind orelse return coordinator.refuse(
                arena,
                "plan: kind is task, report, review or fix.",
                .{},
            );
            const named = args.plan != 0;
            const step = args.step;
            return coordinator.plan_entry(arena, id, step, kind, args.verdict, args.text, named);
        },
        .create, .step, .show => {},
        .decide => return coordinator.plan_decide(arena, id, args, now),
        .list => return coordinator.plan_list(arena),
        .drop => return coordinator.plan_drop(arena, id),
        .continuation => return coordinator.refuse(
            arena,
            "plan: {t} is not available through this tool",
            .{args.action.?},
        ),
    }
    if (args.action == .show and id == 0) return coordinator.refuse(
        arena,
        "plan: no readable current planner database (not created or migrated)",
        .{},
    );
    if (id == 0) return coordinator.refuse(
        arena,
        "no plan: plan{{title=..., steps={{...}}}} creates one",
        .{},
    );
    if (args.step != 0) {
        const state: ?planner.StepState = if (args.state.len == 0) null else std.meta.stringToEnum(
            planner.StepState,
            args.state,
        ) orelse
            return coordinator.refuse(
                arena,
                "plan.state must be one of: todo, active, done, skipped, blocked",
                .{},
            );
        return coordinator.change_step(arena, id, args.step, .{
            .state = state,
            .brief = args.brief,
            .who = args.who,
            .needs = args.needs,
            .uses = args.uses,
            .accept = args.accept,
            .notes = args.notes,
            .skills = if (args.skills) |names| try coordinator.step_skills(arena, names) else null,
            .checker = coordinator.caller.id,
            .owner = true,
        }, now);
    }
    const loaded = (try planner.load(
        coordinator.planner_db,
        arena,
        id,
    )) orelse {
        if (coordinator.caller.plan == 0 and args.action == .show) return coordinator.refuse(
            arena,
            "plan: no readable current planner database (not created or migrated)",
            .{},
        );
        return coordinator.refuse(arena, "No plan P{d}.", .{id});
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    try planner.write_outline(&out.writer, loaded);
    try planner.write_decisions(coordinator.planner_db, &out.writer, id);
    if (args.plan == 0) try coordinator.write_other_plans(&out.writer, id);
    return .{ .text = out.written() };
}

/// The caller's other open plans in this project, after plan show of `shown`, the newest
/// one: writes then need plan=N. Nothing when there is no other.
fn write_other_plans(
    coordinator: *Coordinator,
    out: *std.Io.Writer,
    shown: i64,
) CallError!void {
    if (coordinator.caller.session.len == 0) return;
    var rows = try coordinator.planner_db.prepare("SELECT id FROM plan WHERE cwd = ?1 AND " ++
        "session = ?2 AND state = 0 ORDER BY id DESC LIMIT 20");
    defer rows.finalize();
    try rows.bind_text(1, coordinator.caller.cwd);
    try rows.bind_text(2, coordinator.caller.session);
    var count: u32 = 0;
    while (try rows.step()) {
        const id = rows.column_int(0);
        if (id == shown) continue;
        if (count == 0) {
            try out.print("\nShown: P{d}, the newest of your open plans; writes need plan=N " ++
                "while more than one is open. Your other open plans: P{d}", .{ shown, id });
        } else {
            try out.print(", P{d}", .{id});
        }
        count += 1;
    }
    if (count > 0) try out.writeAll(" (plan=N).");
}

/// One step change of plan `id` through the planner: the planner's line on success, the
/// reason by its text on a refusal. A plan that ends is no longer the caller's.
fn change_step(
    coordinator: *Coordinator,
    arena: Allocator,
    id: i64,
    n: u32,
    update: planner.StepUpdate,
    now: i64,
) CallError!Result {
    const before = try planner.load(coordinator.planner_db, arena, id);
    switch (try planner.set_step(coordinator.planner_db, arena, id, n, update, now)) {
        .ok => |changed| {
            if (changed.plan_ended and coordinator.caller.plan == id) coordinator.caller.plan = 0;
            // A step that changed was read before: its plan and step exist.
            return .{ .text = try step_change_text(arena, before.?, n, changed, update.brief) };
        },
        .refused => |why| return coordinator.refuse(arena, "plan: {s}", .{
            try step_refusal_text(arena, before, id, n, update, why),
        }),
    }
}

/// The planner's line for a changed step: its new state, the step made active or the
/// steps that can start now, and the end of the plan. `before`: the plan before the change.
fn step_change_text(
    arena: Allocator,
    before: planner.Plan,
    n: u32,
    changed: planner.Changed,
    brief: []const u8,
) Allocator.Error![]const u8 {
    assert(n >= 1 and n <= before.steps.len);
    const loaded = before;
    loaded.steps[n - 1].state = changed.state;
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.print("P{d} step {d} {s}: {t}", .{
        loaded.id, n, try link.quote_alloc(arena, loaded.steps[n - 1].title), changed.state,
    }) catch return error.OutOfMemory;
    if ((try planner.clip_brief(arena, brief)).len > 0) {
        writer.writeAll(" (brief kept)") catch return error.OutOfMemory;
    }
    if (planner.ended(changed.state)) {
        var have_active = false;
        var free: [planner.PLAN_STEPS_MAX]u32 = undefined;
        var free_len: u32 = 0;
        for (loaded.steps) |other| {
            have_active = have_active or other.state == .active;
            if (other.state != .todo or loaded.waits_for(other.n) != 0) continue;
            free[free_len] = other.n;
            free_len += 1;
        }
        if (changed.next_active != 0) {
            writer.print("; next: step {d} {s} is active", .{
                changed.next_active,
                try link.quote_alloc(arena, loaded.steps[changed.next_active - 1].title),
            }) catch return error.OutOfMemory;
        } else if (have_active and free_len > 0) {
            writer.writeAll("; can start now: steps ") catch return error.OutOfMemory;
            write_numbers(writer, free[0..free_len]) catch return error.OutOfMemory;
        }
    }
    if (changed.plan_ended) {
        var done: u32 = 0;
        for (loaded.steps) |step| done += @intFromBool(step.state == .done);
        writer.print("; every step ended: P{d} {s} done ({d}/{d} steps) and removed from " ++
            "the planner", .{
            loaded.id, try link.quote_alloc(arena, loaded.title), done, loaded.steps.len,
        }) catch return error.OutOfMemory;
    }
    return out.written();
}

/// Why the planner refused a step change, in its own words. `before`: the plan read
/// before the call; null when there is no such plan.
fn step_refusal_text(
    arena: Allocator,
    before: ?planner.Plan,
    id: i64,
    n: u32,
    update: planner.StepUpdate,
    why: planner.Refusal,
) Allocator.Error![]const u8 {
    const loaded = before orelse return arena.print("no plan P{d}", .{id});
    switch (why) {
        .no_plan => return arena.print("no plan P{d}", .{id}),
        .not_open => return arena.print("P{d} is {t}", .{ id, loaded.state }),
        .no_step => return arena.print("P{d} has steps 1-{d}", .{ id, loaded.steps.len }),
        .too_many_criteria => return "accept has at most 8 criteria.",
        .checker_not_allowed => return "only another agent or the plan's owner may check " ++
            "this step.",
        .no_title, .too_many_steps, .no_decision => return "planner write failed",
        .needs_first, .bad_link, .unchecked, .failed, .bad_criterion, .bad_text => {},
    }
    assert(n >= 1 and n <= loaded.steps.len);
    const step = loaded.steps[n - 1];
    switch (why) {
        .needs_first => {
            var waiting: [planner.PLAN_STEPS_MAX]u32 = undefined;
            var count: u32 = 0;
            const set = loaded.waits_for(n);
            for (step.needs) |b| if (set & (@as(u32, 1) << @intCast(b)) != 0) {
                waiting[count] = b;
                count += 1;
            };
            var out: std.Io.Writer.Allocating = .init(arena);
            out.writer.print("step {d} needs step ", .{n}) catch return error.OutOfMemory;
            write_numbers(&out.writer, waiting[0..count]) catch return error.OutOfMemory;
            out.writer.writeAll(" to end first") catch return error.OutOfMemory;
            return out.written();
        },
        .bad_link => for ([_]?[]const i64{ update.needs, update.uses }, [_][]const u8{
            "needs", "uses",
        }) |list, kind| for (@as([]const i64, list orelse &.{})) |b| {
            if (b < 1 or b > loaded.steps.len or b == n) {
                return arena.print("invalid {s} step {d}", .{ kind, b });
            }
        },
        .bad_text => {
            for (update.checks) |check| {
                if (check.note.len > planner.NOTE_BYTES_MAX) return "check note exceeds 500 bytes.";
            }
            const notes: []const u8 = update.notes orelse "";
            if (notes.len > 4096) return "notes exceed 4096 bytes.";
            const skills: []const []const u8 = update.skills orelse &.{};
            if (skills.len > planner.STEP_SKILLS_MAX) {
                return arena.print("skills: at most {d} names.", .{planner.STEP_SKILLS_MAX});
            }
        },
        .unchecked, .failed, .bad_criterion => {
            var criteria = step.criteria;
            if (update.accept) |texts| {
                criteria = try arena.alloc(planner.Criterion, texts.len);
                for (criteria, texts, 0..) |*criterion, text, index| {
                    const one_line = text.len > 0 and text.len <= planner.CRITERION_BYTES_MAX and
                        std.mem.findAny(u8, text, "\r\n") == null;
                    if (!one_line) return arena.print("criterion {d} must be a nonempty single " ++
                        "line of at most 240 bytes.", .{index + 1});
                    criterion.* = .{ .text = text, .pass = null, .note = "" };
                    if (index < step.criteria.len and
                        std.mem.eql(u8, step.criteria[index].text, text))
                    {
                        criterion.* = step.criteria[index];
                    }
                }
            }
            for (update.checks) |check| {
                if (check.k < 1 or check.k > criteria.len) return arena.print(
                    "criterion {d} does not exist: the step has {d} (omit checks when it " ++
                        "has none).",
                    .{ check.k, criteria.len },
                );
                criteria[check.k - 1].pass = check.pass;
                criteria[check.k - 1].note = check.note;
            }
            for (criteria, 1..) |criterion, k| {
                const pass = criterion.pass orelse
                    return arena.print("criterion {d} is unchecked.", .{k});
                if (pass) continue;
                if (criterion.note.len == 0) return arena.print("criterion {d} failed.", .{k});
                return arena.print("criterion {d} failed: {s}.", .{ k, criterion.note });
            }
        },
        else => unreachable,
    }
    return "planner write failed";
}

/// Step numbers as the planner lists them: "[1, 2]".
fn write_numbers(writer: *std.Io.Writer, numbers: []const u32) std.Io.Writer.Error!void {
    try writer.writeByte('[');
    for (numbers, 0..) |number, index| {
        try writer.print("{s}{d}", .{ if (index == 0) "" else ", ", number });
    }
    try writer.writeByte(']');
}

const CheckArg = struct { n: u32, pass: bool, note: []const u8 = "" };

fn plan_list(coordinator: *Coordinator, arena: Allocator) CallError!Result {
    const plans_max = 10;
    var rows = try coordinator.planner_db.prepare(
        "SELECT id, title, state FROM plan WHERE ?1 = '' OR cwd = ?1 " ++
            "ORDER BY updated DESC, id DESC LIMIT ?2",
    );
    defer rows.finalize();
    try rows.bind_text(1, coordinator.caller.cwd);
    try rows.bind_int(2, plans_max);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (0..plans_max) |index| {
        if (!try rows.step()) break;
        const state = std.enums.fromInt(planner.PlanState, rows.column_int(2)) orelse
            return error.Mismatch;
        if (index > 0) try out.writer.writeByte('\n');
        try out.writer.print("P{d} {s} ({t})", .{
            rows.column_int(0), try link.quote_alloc(arena, rows.column_text(1)), state,
        });
    }
    return .{ .text = if (out.written().len == 0) "This project has no plans." else out.written() };
}

fn plan_drop(coordinator: *Coordinator, arena: Allocator, id: i64) CallError!Result {
    const loaded = (try planner.load(coordinator.planner_db, arena, id)) orelse
        return coordinator.refuse(arena, "plan: no open plan to drop.", .{});
    switch (try planner.drop(coordinator.planner_db, id)) {
        .ok => {},
        .refused => return coordinator.refuse(arena, "plan: no open plan to drop.", .{}),
    }
    if (coordinator.caller.plan == id) coordinator.caller.plan = 0;
    var done: u32 = 0;
    for (loaded.steps) |step| done += @intFromBool(step.state == .done);
    return .{ .text = try arena.print(
        "P{d} {s} dropped ({d}/{d} steps done) and removed from the planner.",
        .{ id, try link.quote_alloc(arena, loaded.title), done, loaded.steps.len },
    ) };
}

fn plan_decide(
    coordinator: *Coordinator,
    arena: Allocator,
    id: i64,
    args: PlanArgs,
    now: i64,
) CallError!Result {
    if (id == 0) return coordinator.refuse(
        arena,
        "plan: this project has no open plan (create one).",
        .{},
    );
    const result = std.mem.trim(u8, args.result, " \t\r\n");
    const decision = if (args.decision) |decision| found: {
        if (decision < 1) return coordinator.refuse(
            arena,
            "plan: decision must be a positive integer",
            .{},
        );
        if (args.what.len != 0) return coordinator.refuse(
            arena,
            "plan: decision=N sets only result; a new decision has no decision field.",
            .{},
        );
        try coordinator.plan_decision_field(arena, .result, result);
        switch (try planner.decision_result(coordinator.planner_db, id, decision, result, now)) {
            .ok => break :found decision,
            .refused => return coordinator.refuse(
                arena,
                "plan: P{d} has no decision D{d}",
                .{ id, decision },
            ),
        }
    } else made: {
        const payload: planner.DecisionIn = .{
            .n = args.step,
            .what = std.mem.trim(u8, args.what, " \t\r\n"),
            .why = std.mem.trim(u8, args.why, " \t\r\n"),
            .evidence = std.mem.trim(u8, args.evidence, " \t\r\n"),
            .result = result,
            .author = if (coordinator.caller.role == .main) "main" else coordinator.caller.id,
        };
        inline for (std.enums.values(DecisionField)) |field| {
            try coordinator.plan_decision_field(arena, field, @field(payload, @tagName(field)));
        }
        switch (try planner.decide(coordinator.planner_db, id, payload, now)) {
            .ok => |decision| break :made decision,
            .refused => |why| return coordinator.refuse(arena, "plan: {s}", .{switch (why) {
                .no_plan => "decide requires an open plan",
                .no_step => "entry step does not exist",
                else => @tagName(why),
            }}),
        }
    };
    return .{ .text = try arena.print("P{d} decision D{d} saved", .{ id, decision }) };
}

const DecisionField = enum { what, why, evidence, result };

fn plan_decision_field(
    coordinator: *Coordinator,
    arena: Allocator,
    field: DecisionField,
    line: []const u8,
) error{ OutOfMemory, Refused }!void {
    if (line.len == 0 and field != .result) {
        return coordinator.refuse(arena, "plan: decide needs {t}", .{field});
    }
    const bytes_max = if (field == .what) planner.DECISION_WHAT_MAX else planner.DECISION_TEXT_MAX;
    if (line.len > bytes_max) {
        return coordinator.refuse(arena, "plan: {t} has at most {d} bytes", .{ field, bytes_max });
    }
    if (std.mem.findAny(u8, line, "\r\n") != null) {
        return coordinator.refuse(arena, "plan: {t} is one line", .{field});
    }
}

fn start_steps(
    coordinator: *Coordinator,
    arena: Allocator,
    id: i64,
    steps: []const StepArg,
    others: planner.Others,
) CallError!Result {
    var text: std.Io.Writer.Allocating = .init(arena);
    const created = (try planner.load(coordinator.planner_db, arena, id)) orelse return coordinator.refuse(arena, "plan: no plan P{d}.", .{id});
    try planner.write_outline(&text.writer, created);
    try planner.write_create_note(coordinator.planner_db, &text.writer, id, others);
    var items: [planner.PLAN_STEPS_MAX]PlanStart = undefined;
    var len: u32 = 0;
    var n: u32 = 0;
    for (steps) |input| {
        // A design step takes the number before its work step; the task is the work step's.
        n += 1 + @as(u32, @intFromBool(input.design));
        const task = input.task orelse continue;
        const result = coordinator.start(arena, .{
            .task = task,
            .step = n,
            .name = input.name,
            .model = input.model,
            .effort = input.effort orelse .{ .number_string = "" },
            .scout = input.scout,
            .scout_skip = input.scout_skip,
            .policy = input.policy,
        }) catch |err| switch (err) {
            error.Refused => Result{ .text = coordinator.last_refusal, .failed = true },
            else => return err,
        };
        if (result.failed) {
            items[len] = .{ .step = n, .@"error" = result.text };
        } else {
            const started = try std.json.parseFromSliceLeaky(
                struct { run: []const u8 },
                arena,
                result.details_json,
                .{ .ignore_unknown_fields = true },
            );
            items[len] = .{ .step = n, .run = started.run };
        }
        len += 1;
        try text.writer.print("\nstep {d}: {s}", .{ n, result.text });
    }
    return .{
        .text = text.written(),
        .created_plan = id,
        .details_json = try std.json.Stringify.valueAlloc(
            arena,
            items[0..len],
            .{ .emit_null_optional_fields = false },
        ),
    };
}

const CloseArgs = struct { step: u32, checks: []const CheckArg = &.{} };

fn close(coordinator: *Coordinator, arena: Allocator, args: CloseArgs) CallError!Result {
    const id = coordinator.caller.plan;
    if (id == 0) return coordinator.refuse(arena, "close needs a plan", .{});
    const checks = try arena.alloc(planner.Check, args.checks.len);
    for (args.checks, checks) |in, *out| out.* = .{ .k = in.n, .pass = in.pass, .note = in.note };
    return coordinator.change_step(arena, id, args.step, .{
        .state = .done,
        .checks = checks,
        .checker = coordinator.caller.id,
        .owner = true,
    }, coordinator.clock.wall_ms());
}

/// `plan`: the plan the caller named; 0: its own plan.
const ReviewArgs = struct { verdict: []const u8, text: []const u8, step: u32 = 0, plan: i64 = 0 };

/// A review entry on a step of the caller's plan.
fn review(coordinator: *Coordinator, arena: Allocator, args: ReviewArgs) CallError!Result {
    const verdict = std.meta.stringToEnum(planner.Verdict, args.verdict) orelse
        return coordinator.refuse(arena, "verdict is approve or changes", .{});
    if (verdict == .none) return coordinator.refuse(arena, "verdict is approve or changes", .{});
    const id = coordinator.caller.plan;
    const named = args.plan != 0;
    return coordinator.plan_entry(arena, id, args.step, .review, verdict, args.text, named);
}

/// An entry on step `n` of plan `id`: one short line says what was saved. A review by any run
/// but a reviewer is stored as its own review. A text above the entry limit is cut, not
/// refused. `plan_named`: the caller gave the plan's number, so a step that does not exist
/// gets the short refusal.
fn plan_entry(
    coordinator: *Coordinator,
    arena: Allocator,
    id: i64,
    n: u32,
    kind: planner.EntryKind,
    verdict: planner.Verdict,
    text: []const u8,
    plan_named: bool,
) CallError!Result {
    if ((kind == .review) != (verdict != .none)) {
        return coordinator.refuse(arena, "plan: invalid entry kind or verdict", .{});
    }
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        return coordinator.refuse(arena, "plan: entry text is empty", .{});
    }
    const who = if (coordinator.caller.role == .main) "main" else coordinator.caller.id;
    const own_review = kind == .review and coordinator.caller.role != .reviewer;
    const author = if (own_review) try arena.print("{s} (own review)", .{who}) else who;
    const body = try planner.entry_clip(arena, text);
    const cut = if (body.len != text.len) " (cut to 64 KiB)" else "";
    // What a reviewer reviews is on no plan step: the verdict goes on its run.
    if (kind == .review and n < 1 and id == 0 and !own_review) {
        const now = coordinator.clock.wall_ms();
        try planner.add_run_verdict(coordinator.planner_db, author, verdict, body, now);
        return .{ .text = try arena.print("review saved on run {s} (no plan step){s}", .{
            author, cut,
        }) };
    }
    const added: planner.Result(i64) = if (id == 0)
        .{ .refused = .no_plan }
    else
        try planner.add_entry(
            coordinator.planner_db,
            id,
            n,
            kind,
            verdict,
            body,
            author,
            coordinator.clock.wall_ms(),
        );
    switch (added) {
        .ok => {},
        .refused => |why| switch (why) {
            .no_plan, .no_step => {
                if (plan_named) {
                    return coordinator.refuse(arena, "plan: entry step does not exist", .{});
                }
                const no_step = try coordinator.entry_no_step_text(arena, id, n);
                return coordinator.refuse(arena, "{s}", .{no_step});
            },
            .bad_text => return coordinator.refuse(arena, "plan: entry text is empty", .{}),
            else => return coordinator.refuse(arena, "plan: planner entry write failed", .{}),
        },
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("P{d}.{d} {t} saved{s}", .{ id, n, kind, cut });
    if (own_review) {
        try out.writer.print(" as {s}: no reviewer run (of=) recorded it.", .{author});
    }
    if (try coordinator.entry_claims_done(arena, id, n, who, text)) {
        try out.writer.print("\nAn entry records text; it does not close the step. Close it " ++
            "with step_done{{step={d}}}.", .{n});
    }
    return .{ .text = out.written() };
}

/// The refusal of an entry for a step that does not exist when the caller named no plan:
/// what it can write to and how to find it.
fn entry_no_step_text(
    coordinator: *Coordinator,
    arena: Allocator,
    id: i64,
    n: u32,
) CallError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    if (id == 0) {
        try out.writer.writeAll("plan: entry needs plan=N: you have no open plan.");
    } else {
        try out.writer.print("plan: P{d} has no step {d}: give plan=N and step=N.", .{ id, n });
    }
    // The open plans among the project's 10 newest, at most 5.
    var rows = try coordinator.planner_db.prepare(
        "SELECT id, state FROM plan WHERE ?1 = '' OR cwd = ?1 " ++
            "ORDER BY updated DESC, id DESC LIMIT 10",
    );
    defer rows.finalize();
    try rows.bind_text(1, coordinator.caller.cwd);
    var shown: u32 = 0;
    while (try rows.step()) {
        if (shown == 5) break;
        if (rows.column_int(1) != @backingInt(planner.PlanState.open)) continue;
        try out.writer.print("{s} P{d}", .{
            if (shown == 0) " Open plans here:" else ",", rows.column_int(0),
        });
        shown += 1;
    }
    if (shown > 0) try out.writer.writeByte('.');
    try out.writer.writeAll(" me() shows your plan and step; plan{action=\"list\"} lists this " ++
        "project's plans.");
    return out.written();
}

/// An entry from the step's owner (or the plan's session) that says the open step is
/// done: the model meant to close it.
fn entry_claims_done(
    coordinator: *Coordinator,
    arena: Allocator,
    id: i64,
    n: u32,
    who: []const u8,
    text: []const u8,
) CallError!bool {
    const loaded = (try planner.load(coordinator.planner_db, arena, id)) orelse return false;
    if (n < 1 or n > loaded.steps.len) return false;
    const step = loaded.steps[n - 1];
    if (step.state == .done or step.state == .skipped) return false;
    if (!std.mem.eql(u8, step.who, who) and
        !std.mem.eql(u8, loaded.session, coordinator.caller.session)) return false;
    for ([_][]const u8{ "done", "complete", "finished" }) |word| {
        if (std.ascii.findIgnoreCase(text, word) != null) return true;
    }
    return false;
}

pub const MsgArgs = struct {
    to: []const u8 = "",
    text: []const u8,
    call: bool = false,
    reply: i64 = 0,
    urgent: bool = false,
    /// A direct msg call: a send to an ended child is undeliverable mail, no resume.
    direct: bool = false,
    /// A send or call: a repeat with the same request id sends nothing and returns the
    /// mail of the first (docs/workers.md, decision 11); "": none.
    request_id: []const u8 = "",
    /// The place of a net run that takes the text as a token; `to` is "net_<run>". "": none.
    place: []const u8 = "",
};

/// The fields of a direct msg call as it reads them: an unknown field is ignored; a value of
/// another type makes the arguments no JSON.
const MsgToolArgs = struct {
    action: []const u8 = "",
    to: []const u8 = "",
    text: []const u8 = "",
    urgent: bool = false,
    id: i64 = 0,
    timeout: f64 = 0,
    request_id: []const u8 = "",
};

const MsgAction = enum { progress, send, call, reply, read, forward, sent };

/// The head of ymir's approval mail: a msg text that starts with it is refused.
const MAIL_APPROVAL_PREFIX = "[ymir approval] ";
const MSG_SPACE = " \t\r\n\x0b\x0c";

fn dispatch_msg(coordinator: *Coordinator, arena: Allocator, args_json: []const u8) CallError!Result {
    var input = try parse(std.json.Value, arena, args_json);
    if (input != .object) return coordinator.msg_action(arena, input);
    // The msg{} helper of a script with no coordination has no action: the catalog's msg
    // serves it (codemode helpers).
    const action = input.object.get("action") orelse {
        catalog_module.empty_lists(MsgArgs, arena, &input);
        return coordinator.msg(arena, try std.json.parseFromValueLeaky(MsgArgs, arena, input, .{}));
    };
    const to = input.object.get("to") orelse .null;
    const send = action == .string and std.mem.eql(u8, action.string, "send");
    if (send and to == .array and coordinator.in_script) {
        return send_each(coordinator, arena, input, to.array.items);
    }
    return coordinator.msg_action(arena, input);
}

/// The msg{} helper's send, call or reply (runner/coordination.zig msg).
pub fn helper_msg(
    coordinator: *Coordinator,
    arena: Allocator,
    args: MsgArgs,
) Allocator.Error!Result {
    return coordinator.msg(arena, args) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Refused => .{ .text = coordinator.last_refusal, .failed = true },
        else => .{ .text = try arena.print("msg failed: {t}", .{err}), .failed = true },
    };
}

/// A direct msg call: its arguments read in the order of the reference msg tool.
fn msg_action(coordinator: *Coordinator, arena: Allocator, input: std.json.Value) CallError!Result {
    if (input != .object) return coordinator.refuse(arena, "msg: the arguments are not JSON", .{});
    // Keep the same string values in the checked arguments and in the forwarded call.
    for ([_][]const u8{ "action", "to", "text" }) |key| {
        const field = input.object.getPtr(key) orelse continue;
        switch (field.*) {
            .null => field.* = .{ .string = "" },
            .string => {},
            else => return coordinator.refuse(arena, "msg: the arguments are not JSON", .{}),
        }
    }
    const args = std.json.parseFromValueLeaky(MsgToolArgs, arena, input, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return coordinator.refuse(arena, "msg: the arguments are not JSON", .{}),
    };
    const action = std.meta.stringToEnum(MsgAction, args.action);
    const head = std.mem.trimStart(u8, args.text, MSG_SPACE);
    if (action != .read and std.mem.startsWith(u8, head, MAIL_APPROVAL_PREFIX)) {
        return coordinator.refuse(arena, MSG_APPROVAL_REFUSED, .{});
    }
    const me = coordinator.caller.id;
    switch (action orelse return coordinator.refuse(arena, "{s}", .{
        try unknown_action(arena, "msg", args.action),
    })) {
        .sent => return coordinator.sent(arena, .{ .action = "sent", .id = args.id }),
        .read => {
            if (args.id != 0) {
                const asked = try db_module.mail_get(coordinator.db, arena, args.id);
                const mine = if (asked) |m| m.call and std.mem.eql(u8, m.sender, me) else false;
                if (!mine) return coordinator.refuse(
                    arena,
                    "msg read: #{d} is not a call of yours",
                    .{args.id},
                );
            } else if (args.timeout <= 0 and coordinator.wait_scope == null) {
                return coordinator.read_inbox(arena);
            }
            return coordinator.msg_native(arena, input);
        },
        .reply => {
            const mail = try db_module.mail_get(coordinator.db, arena, args.id);
            const mine = if (mail) |m| std.mem.eql(u8, m.recipient, me) else false;
            if (!mine) return coordinator.refuse(
                arena,
                "msg reply: no message #{d} of yours",
                .{args.id},
            );
            if (mail.?.kind() == .approval) {
                return coordinator.refuse(arena, MSG_APPROVAL_REFUSED, .{});
            }
            if (coordinator.caller.role != .oracle) {
                if (try handle_error(coordinator.db, args.id)) |why| {
                    return coordinator.refuse(arena, "msg reply: {s}", .{why});
                }
            }
            return coordinator.msg_native(arena, input);
        },
        .forward => return coordinator.forward(arena, args),
        .progress => if (args.urgent or args.id != 0) return coordinator.refuse(
            arena,
            "msg progress: urgent and reply id are not supported; use send/call/reply for " ++
                "actionable messages",
            .{},
        ),
        .send, .call => {},
    }
    if (std.mem.trim(u8, args.text, MSG_SPACE).len == 0) {
        return coordinator.refuse(arena, "msg: the text is empty", .{});
    }
    const resolved = try resolve_to(coordinator.db, arena, me, args.to);
    const recipients: []const []const u8 = if (resolved) |to|
        try msg_recipients(coordinator.db, arena, coordinator.caller, to)
    else
        &.{};
    if (recipients.len == 0 or (action.? == .call and recipients.len > 1)) {
        if (std.mem.trim(u8, args.to, MSG_SPACE).len == 0) return coordinator.refuse(
            arena,
            "msg {s}: to is required: \"supervisor\", parent(), a worker id or name, \"*\" " ++
                "(your tree) or an array of these",
            .{args.action},
        );
        return coordinator.refuse(
            arena,
            "msg: nobody to {s} as {s} (\"supervisor\", parent(), a live worker's id or name, " ++
                "\"*\" or an array of these)",
            .{ args.action, try link.quote_alloc(arena, args.to) },
        );
    }
    if (action.? == .progress) return coordinator.progress(arena, resolved.?, args.text);
    var one = input;
    try one.object.put(arena, "to", .{ .string = resolved.? });
    return coordinator.msg_native(arena, one);
}

/// A checked send, call, reply or read: the runner's msg when it has one, else this
/// coordinator's own.
fn msg_native(coordinator: *Coordinator, arena: Allocator, input: std.json.Value) CallError!Result {
    if (coordinator.control.msg_fn) |native| return native(
        coordinator.control.context,
        arena,
        try std.json.Stringify.valueAlloc(arena, input, .{}),
    );
    const args = std.json.parseFromValueLeaky(MsgToolArgs, arena, input, .{
        .ignore_unknown_fields = true,
    }) catch return coordinator.refuse(arena, "msg: the arguments are not JSON", .{});
    const action = std.meta.stringToEnum(MsgAction, args.action) orelse unreachable;
    return switch (action) {
        .send, .call, .reply => coordinator.msg(arena, .{
            .to = args.to,
            .text = args.text,
            .call = action == .call,
            .reply = if (action == .reply) args.id else 0,
            .urgent = args.urgent,
            .direct = true,
            .request_id = args.request_id,
        }),
        .read, .progress, .forward, .sent => coordinator.refuse(
            arena,
            "msg: {t} is not available here",
            .{action},
        ),
    };
}

/// Why call `id` cannot be answered now: it has an answer, or it went to another handler.
fn handle_error(db: db_module.Db, id: i64) CallError!?[]const u8 {
    var buffer: [512]u8 = undefined;
    const original = if (try db_module.forward_get(db, &buffer, id)) |f| f.original else id;
    if (try db_module.answer_of(db, original) != null) return "already answered";
    if (try db_module.route_get(db, &buffer, id) != null) return "routed to another handler";
    return null;
}

/// Where a msg to `to` goes: a run id (by id or a live run's name), a session address, `*`;
/// "supervisor" is the caller's parent. null: nobody.
fn resolve_to(
    db: db_module.Db,
    arena: Allocator,
    me: []const u8,
    to: []const u8,
) CallError!?[]const u8 {
    if (std.meta.stringToEnum(RecipientAlias, to)) |alias| {
        return resolve_alias(db, arena, me, alias);
    }
    if (std.mem.eql(u8, to, EVERYONE)) return to;
    if (std.mem.startsWith(u8, to, SESSION_PREFIX)) return to;
    var statement = try db.prepare(
        "SELECT id FROM run WHERE id = ?1 OR " ++
            "(name = ?1 AND state IN ('queued', 'running', 'sleeping')) " ++
            "ORDER BY id = ?1 DESC, created DESC LIMIT 1",
    );
    defer statement.finalize();
    try statement.bind_text(1, to);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

/// msg progress: history rows for the recipients; nobody is woken.
fn progress(
    coordinator: *Coordinator,
    arena: Allocator,
    to: []const u8,
    text: []const u8,
) CallError!Result {
    const now = coordinator.clock.wall_ms();
    const recipients = try msg_recipients(coordinator.db, arena, coordinator.caller, to);
    for (recipients) |recipient| {
        _ = try db_module.mail_send(coordinator.db, .{
            .event_kind = .message,
            .sender = coordinator.caller.id,
            .recipient = recipient,
            .text = text,
            .read = true,
        }, now);
    }
    return .{ .text = "Progress recorded in history; no recipient notified." };
}

/// msg forward: mail `id` of the caller goes to its supervisor as a call whose answer goes
/// to the mail's writer; the caller gets a copy of the answer.
fn forward(coordinator: *Coordinator, arena: Allocator, args: MsgToolArgs) CallError!Result {
    const db = coordinator.db;
    const me = coordinator.caller.id;
    const mail = (try db_module.mail_get(db, arena, args.id)) orelse
        return coordinator.refuse(arena, "msg forward: no message #{d} of yours", .{args.id});
    if (!std.mem.eql(u8, mail.recipient, me)) {
        return coordinator.refuse(arena, "msg forward: no message #{d} of yours", .{args.id});
    }
    if (try handle_error(db, args.id)) |why| {
        return coordinator.refuse(arena, "msg forward: {s}", .{why});
    }
    const up = (try resolve_to(db, arena, me, SUPERVISOR)) orelse return coordinator.refuse(
        arena,
        "msg forward: you have no supervisor; decide it yourself or ask the user",
        .{},
    );
    var original = mail.id;
    var origin = mail.sender;
    var buffer: [512]u8 = undefined;
    if (try db_module.forward_get(db, &buffer, mail.id)) |f| {
        original = f.original;
        origin = try arena.dupe(u8, f.origin);
    }
    var text = try arena.print(
        "Forwarded by {s} from {s}; your reply goes straight to {s}.\n{s}",
        .{ who_name(me), who_name(origin), who_name(origin), mail.text },
    );
    if (std.mem.trim(u8, args.text, MSG_SPACE).len > 0) {
        text = try arena.print("{s}\n\nNote from {s}: {s}", .{ text, who_name(me), args.text });
    }
    const now = coordinator.clock.wall_ms();
    const id = try db_module.mail_send(db, .{
        .event_kind = .call,
        .priority = outgoing_priority(args.urgent, .call),
        .sender = me,
        .recipient = up,
        .text = text,
        .urgent = args.urgent,
        .call = true,
    }, now);
    try db_module.forward_put(db, id, .{ .original = original, .by = me, .origin = origin });
    try db_module.route_put(db, mail.id, .{ .forward = id });
    try db_module.mail_mark(db, mail.id);
    if (coordinator.ring) |ring| ring(up);
    return .{ .text = try arena.print(
        "Forwarded #{d} to {s} as #{d}; the answer goes to {s}, you get a copy.",
        .{ mail.id, who_name(up), id, who_name(origin) },
    ) };
}

/// The refusal of an unknown action: the tool's actions, and the tool that has the action.
pub fn unknown_action(
    arena: Allocator,
    tool: []const u8,
    action: []const u8,
) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("{s}: unknown action {s}.", .{ tool, try link.quote_alloc(arena, action) }) catch
        return error.OutOfMemory;
    for (TOOLS) |t| if (std.mem.eql(u8, t.name, tool)) {
        w.writeAll(" Actions:") catch return error.OutOfMemory;
        for (try actions_of(arena, t.schema_json), 0..) |name, i| {
            w.print("{s} {s}", .{ if (i > 0) "," else "", name }) catch return error.OutOfMemory;
        }
        w.writeByte('.') catch return error.OutOfMemory;
    };
    for (TOOLS) |t| if (!std.mem.eql(u8, t.name, tool)) {
        for (try actions_of(arena, t.schema_json)) |name| if (std.mem.eql(u8, name, action)) {
            w.print(" {s} is a {s} action: call {s} with action={s}.", .{
                action, t.name, t.name, try link.quote_alloc(arena, action),
            }) catch return error.OutOfMemory;
        };
    };
    return out.written();
}

/// The `action` enum of a tool schema; empty when it has none.
fn actions_of(arena: Allocator, schema_json: []const u8) Allocator.Error![]const []const u8 {
    const schema = std.json.parseFromSliceLeaky(std.json.Value, arena, schema_json, .{}) catch
        return &.{};
    if (schema != .object) return &.{};
    const properties = schema.object.get("properties") orelse return &.{};
    if (properties != .object) return &.{};
    const field = properties.object.get("action") orelse return &.{};
    if (field != .object) return &.{};
    const values = field.object.get("enum") orelse return &.{};
    if (values != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (values.array.items) |v| if (v == .string) try out.append(arena, v.string);
    return out.items;
}

const MsgFn = *const fn (
    context: *anyopaque,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!Result;

/// msg send with `to` as an array of ids (a script's siblings()): one send per id, one
/// `ID: RESULT` line each; it fails when any send failed.
fn send_each(
    coordinator: *Coordinator,
    arena: Allocator,
    input: std.json.Value,
    ids: []const std.json.Value,
) CallError!Result {
    if (ids.len == 0) return .{ .text = "msg send: to is an empty list", .failed = true };
    var one = input;
    var text: std.Io.Writer.Allocating = .init(arena);
    var failed = false;
    for (ids, 0..) |id, index| {
        if (index > 0) try text.writer.writeByte('\n');
        if (id != .string) {
            try text.writer.writeAll("?: msg send: to must list ids (strings)");
            failed = true;
            continue;
        }
        try one.object.put(arena, "to", id);
        const line: Result = coordinator.msg_action(arena, one) catch |err| switch (err) {
            error.Refused => .{ .text = coordinator.last_refusal, .failed = true },
            else => |rest| return rest,
        };
        try text.writer.print("{s}: {s}", .{ id.string, line.text });
        if (line.failed) failed = true;
    }
    return .{ .text = text.written(), .failed = failed };
}

/// Take only the caller's unread mail. An oracle can take only the questions it handles.
pub fn read_inbox(coordinator: *Coordinator, arena: Allocator) CallError!Result {
    const caller = coordinator.caller;
    const mails = if (caller.role == .oracle)
        try db_module.oracle_take(coordinator.db, arena, caller.id, caller.session, db_module.ROWS_MAX)
    else
        try db_module.mail_take(coordinator.db, arena, caller.id, db_module.ROWS_MAX);
    if (mails.len == 0) return .{ .text = "No unread messages." };
    var text: std.Io.Writer.Allocating = .init(arena);
    for (mails, 0..) |*mail, index| {
        if (index > 0) try text.writer.writeAll("\n\n");
        try mail.write_prompt(&text.writer);
    }
    return .{ .text = text.written(), .mail_taken = true };
}

const SentArgs = struct { action: []const u8, id: i64 = 0 };
/// msg sent shows this many of the caller's newest messages.
const SENT_LIST = 20;
/// The bytes of each text that msg sent shows.
const SENT_PREVIEW = 60;

/// msg sent: the caller's newest messages (or message `id`) with their delivery states.
fn sent(coordinator: *Coordinator, arena: Allocator, args: SentArgs) CallError!Result {
    const me = coordinator.caller.id;
    const mails = if (args.id != 0) one: {
        const mail = (try db_module.mail_get(coordinator.db, arena, args.id)) orelse
            return coordinator.refuse(arena, "msg sent: no message #{d} of yours", .{args.id});
        if (!std.mem.eql(u8, mail.sender, me))
            return coordinator.refuse(arena, "msg sent: no message #{d} of yours", .{args.id});
        break :one try arena.dupe(db_module.Mail, &.{mail});
    } else try db_module.mail_sent(coordinator.db, arena, me, SENT_LIST);
    if (mails.len == 0) return .{ .text = "You sent no messages." };
    const now = coordinator.clock.wall_ms();
    var text: std.Io.Writer.Allocating = .init(arena);
    for (mails, 0..) |*mail, index| {
        const kind = if (mail.call) "call" else if (mail.reply_to != 0) "reply" else "message";
        try text.writer.print("{s}#{d} {s} to {s}, {s} ago: {s} · ", .{
            if (index > 0) "\n" else "",
            mail.id,
            kind,
            who_name(mail.recipient),
            try age_text(arena, @divTrunc(now - mail.at, 1000)),
            try mail_state_text(coordinator.db, arena, mail),
        });
        const line = mail.text[0 .. std.mem.findScalar(u8, mail.text, '\n') orelse mail.text.len];
        if (line.len <= SENT_PREVIEW) {
            try text.writer.writeAll(line);
        } else {
            try text.writer.print("{s}…", .{clip_utf8(line, SENT_PREVIEW)});
        }
    }
    return .{ .text = text.written() };
}

/// The delivery state of a sent message as one phrase: "queued", "delivered 40 s after
/// sending", "answered (#7)", "undeliverable: yw_1 ended (done)".
fn mail_state_text(
    db: db_module.Db,
    arena: Allocator,
    mail: *const db_module.Mail,
) CallError![]const u8 {
    if (mail.failed.len > 0) return arena.print("undeliverable: {s}", .{mail.failed});
    if (mail.call) if (try db_module.answer_of(db, mail.id)) |answer| {
        return arena.print("answered (#{d})", .{answer});
    };
    if (!mail.read) return "queued";
    if (mail.delivered_ms <= 0) return "delivered";
    const seconds = @divTrunc(@max(mail.delivered_ms - mail.at, 0), 1000);
    if (seconds < 60) return arena.print("delivered {d} s after sending", .{seconds});
    if (seconds < 3600) {
        return arena.print("delivered {d} min after sending", .{@divTrunc(seconds, 60)});
    }
    return arena.print("delivered {d} h {d} min after sending", .{
        @divTrunc(seconds, 3600),
        @mod(@divTrunc(seconds, 60), 60),
    });
}

const BodyKind = enum { finding, decision };
const BODY_KINDS = std.StaticStringMap(BodyKind).initComptime(.{
    .{ "[ymir finding] ", .finding },
    .{ "[ymir decision] ", .decision },
});

fn outgoing_kind(args: MsgArgs) db_module.MailKind {
    if (args.call) return .call;
    const prefix_end = std.mem.findScalar(u8, args.text, ']') orelse return .message;
    if (prefix_end + 2 > args.text.len) return .message;
    return switch (BODY_KINDS.get(args.text[0 .. prefix_end + 2]) orelse return .message) {
        .finding => .finding,
        .decision => .decision,
    };
}

fn outgoing_priority(urgent: bool, kind: db_module.MailKind) db_module.MailPriority {
    if (urgent) return .interrupt;
    return switch (kind) {
        .call, .reply, .finding, .decision => .interrupt,
        else => .normal,
    };
}

/// The address of a net run: "net_" and the run id.
pub const NET_PREFIX = "net_";
/// The start of a net run's address that routes a msg to the net with no place given.
const NET_RUN_PREFIX = NET_PREFIX ++ "nr_";

/// msg{to="net_<run>", place, text}: the text, as a Lua string, becomes a token on an inbox
/// place of the run (docs/workers.md, "Inbox"). The host's driver sees it on the next poke.
fn msg_net(coordinator: *Coordinator, arena: Allocator, args: MsgArgs) CallError!Result {
    if (!std.mem.startsWith(u8, args.to, NET_PREFIX)) return coordinator.refuse(
        arena,
        "msg: place= needs a net address: to=\"net_<run>\"",
        .{},
    );
    const id = args.to[NET_PREFIX.len..];
    if (args.place.len == 0) return coordinator.refuse(
        arena,
        "msg to a net needs place=: msg{{to=\"{s}\", place=\"P\", text=\"...\"}}",
        .{args.to},
    );
    const found = resolve_net_run(coordinator.db, arena, args.to) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return coordinator.refuse(arena, "msg failed: {t}", .{err}),
    } orelse return coordinator.refuse(arena, "msg: no net run {s}", .{id});
    if (try coordinator.admit_peer_run(arena, args.to)) |denied| return denied;
    const put = coordinator.put_net_token(arena, found.id, args.place, args.text) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return coordinator.refuse(arena, "msg failed: {t}", .{err}),
        };
    return switch (put) {
        .put => .{
            .text = try arena.print(
                "Put a token on place \"{s}\" of net run {s}.",
                .{ args.place, id },
            ),
            .details_json = try std.json.Stringify.valueAlloc(
                arena,
                .{ .run = id, .place = args.place },
                .{},
            ),
        },
        .unknown => coordinator.refuse(arena, "msg: no net run {s}", .{id}),
        .not_live => |state| coordinator.refuse(
            arena,
            "msg: the net run {s} is {t}; it takes no message",
            .{ id, state },
        ),
        .no_inbox => |places| coordinator.refuse(
            arena,
            "msg: the net run {s} has no inbox place \"{s}\"; its inbox places: {s}",
            .{ id, args.place, places },
        ),
        .refused => |why| coordinator.refuse(
            arena,
            "msg: the net run {s} refused the token: {s}",
            .{ id, why },
        ),
    };
}

/// The start tokens that the `tokens` field of a net start gives at most, over all places.
const NET_START_TOKENS_MAX = 256;
const NET_TOKENS_SHAPE = "start: tokens is a table of place names, each a list of " ++
    "strings, numbers or booleans: tokens={job={\"first\"}}";

/// start{net=<markdown>, tokens?}: a net run, an actor under the caller. Its address is
/// "net_<run>": worker{id} shows it, worker{id, cancel=true} stops it, msg{to, place, text}
/// puts a token, and its end comes to the caller as mail (docs/workers.md, "Nets").
pub fn net_start(
    coordinator: *Coordinator,
    arena: Allocator,
    text: []const u8,
    tokens: std.json.Value,
) Allocator.Error!Result {
    const start_tokens = net_start_tokens(arena, tokens) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadTokens => return .{ .text = NET_TOKENS_SHAPE, .failed = true },
        error.TooManyTokens => return .{
            .text = try arena.print("start: tokens gives at most {d} tokens", .{
                NET_START_TOKENS_MAX,
            }),
            .failed = true,
        },
    };
    var id_buffer: [19]u8 = undefined;
    const id = coordinator.new_net_id(&id_buffer);
    const started = nets.engine.start(
        arena,
        arena,
        coordinator.db,
        id,
        text,
        start_tokens,
        coordinator.caller.id,
        coordinator.clock.wall_ms(),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .text = try arena.print("start net failed: {t}", .{err}),
            .failed = true,
        },
    };
    var run = switch (started) {
        .run => |run| run,
        .refused => |refusals| return .{
            .text = try arena.print("start net refused:\n{s}", .{
                try net_helper.format_refusals(arena, text, refusals),
            }),
            .failed = true,
        },
        .failed => |why| return .{
            .text = try arena.print("start net failed: {s}", .{why}),
            .failed = true,
        },
    };
    defer run.deinit(arena);
    const address = try arena.print(NET_PREFIX ++ "{s}", .{run.id});
    var receipt: std.Io.Writer.Allocating = .init(arena);
    try net_helper.format_run_receipt(&receipt.writer, &run, null, null);
    const out = try arena.print(
        "Started {s}; its end comes as mail. worker{{id=\"{s}\"}}: status; " ++
            "cancel=true: stop.\n{s}",
        .{ address, address, receipt.written() },
    );
    return .{
        .text = out,
        .details_json = try std.json.Stringify.valueAlloc(arena, .{ .run = address }, .{}),
    };
}

/// The project folder of net strategies under the caller's working folder: `NAME.md` is the
/// strategy NAME (docs/workers.md, "Strategies").
pub const NET_STRATEGY_FOLDER = ".ymir/nets";
/// The folder entries that the list of known strategies reads at most.
const NET_STRATEGY_ENTRIES_MAX = 1024;
/// The names that the refusal of an unknown strategy lists at most.
const NET_STRATEGIES_LISTED_MAX = 32;
const NET_STRATEGIES_NONE = "none; a project strategy is " ++ NET_STRATEGY_FOLDER ++ "/NAME.md";
const NET_STRATEGY_NAME = "start: net_strategy is a name of a-z, 0-9, _ and -, at most 64 " ++
    "bytes: start{net_strategy=\"lane\"}";

/// start{net_strategy=NAME, tokens?}: the net text of strategy NAME, started as start{net}.
/// A name resolves in the project folder (NET_STRATEGY_FOLDER); no session, plugin or baked
/// strategy exists yet.
pub fn net_strategy_start(
    coordinator: *Coordinator,
    arena: Allocator,
    name: std.json.Value,
    tokens: std.json.Value,
) Allocator.Error!Result {
    const given = switch (name) {
        .string => |text| text,
        else => return .{ .text = NET_STRATEGY_NAME, .failed = true },
    };
    if (!nets.markdown.net_name_ok(given)) return .{ .text = NET_STRATEGY_NAME, .failed = true };
    // Without the file system no project folder reads: no name is known.
    const io = coordinator.io orelse return .{
        .text = try arena.print("start: no net strategy \"{s}\"; known: {s}", .{
            given,
            NET_STRATEGIES_NONE,
        }),
        .failed = true,
    };
    const file = try std.fs.path.join(arena, &.{
        coordinator.caller.cwd,
        NET_STRATEGY_FOLDER,
        try arena.print("{s}.md", .{given}),
    });
    const text = std.Io.Dir.cwd().readFileAlloc(
        io,
        file,
        arena,
        .limited(nets.markdown.FILE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{
            .text = try arena.print("start: no net strategy \"{s}\"; known: {s}", .{
                given,
                try coordinator.net_strategy_names(arena, io),
            }),
            .failed = true,
        },
        else => return .{
            .text = try arena.print("start: the net strategy \"{s}\" does not read: {t}", .{
                given,
                err,
            }),
            .failed = true,
        },
    };
    return coordinator.net_start(arena, text, tokens);
}

/// The known strategy names, sorted and joined; a note on the folder when there is none.
fn net_strategy_names(
    coordinator: *Coordinator,
    arena: Allocator,
    io: std.Io,
) Allocator.Error![]const u8 {
    const none = NET_STRATEGIES_NONE;
    const folder = try std.fs.path.join(arena, &.{ coordinator.caller.cwd, NET_STRATEGY_FOLDER });
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return none;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    for (0..NET_STRATEGY_ENTRIES_MAX) |_| {
        const entry = (iterator.next(io) catch break) orelse break;
        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        const stem = entry.name[0 .. entry.name.len - ".md".len];
        if (!nets.markdown.net_name_ok(stem)) continue;
        try names.append(arena, try arena.dupe(u8, stem));
    }
    if (names.items.len == 0) return none;
    std.mem.sort([]const u8, names.items, {}, name_less);
    var out: std.Io.Writer.Allocating = .init(arena);
    const listed = @min(names.items.len, NET_STRATEGIES_LISTED_MAX);
    for (names.items[0..listed], 0..) |stem, index| {
        if (index > 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
        out.writer.writeAll(stem) catch return error.OutOfMemory;
    }
    if (names.items.len > listed) out.writer.print(", and {d} more", .{
        names.items.len - listed,
    }) catch return error.OutOfMemory;
    return out.written();
}

fn name_less(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// A net run id: "nr_" and the 16 hex digits of a new worker id, so that its address
/// "net_nr_..." routes a msg to the net (NET_RUN_PREFIX).
fn new_net_id(coordinator: *Coordinator, buffer: *[19]u8) []const u8 {
    var worker_buffer: [19]u8 = undefined;
    const worker_id = coordinator.new_id(&worker_buffer);
    assert(worker_id.len == buffer.len);
    buffer.* = worker_buffer;
    @memcpy(buffer[0..3], "nr_");
    return buffer;
}

/// The start tokens of a `tokens` field: each token is the canonical Lua literal of a JSON
/// string, integer or boolean.
fn net_start_tokens(
    arena: Allocator,
    tokens: std.json.Value,
) error{ OutOfMemory, BadTokens, TooManyTokens }![]const nets.engine.StartToken {
    const places = switch (tokens) {
        .null => return &.{},
        .object => |object| object,
        else => return error.BadTokens,
    };
    var list: std.ArrayList(nets.engine.StartToken) = .empty;
    for (places.keys(), places.values()) |place, items| {
        if (items != .array) return error.BadTokens;
        for (items.array.items) |item| {
            if (list.items.len == NET_START_TOKENS_MAX) return error.TooManyTokens;
            var literal: std.Io.Writer.Allocating = .init(arena);
            const written = switch (item) {
                .string => |string| nets.blocks.write_string(&literal.writer, string),
                .integer => |integer| literal.writer.print("{d}", .{integer}),
                .bool => |flag| literal.writer.writeAll(if (flag) "true" else "false"),
                else => return error.BadTokens,
            };
            written catch return error.OutOfMemory;
            try list.append(arena, .{ .place = place, .token = literal.written() });
        }
    }
    return list.items;
}

const ResolvedNetRun = struct { id: []const u8, summary: nets.store.RunSummary };
/// Resolves a net address ("net_nr_..." or a net_helper id "net_<hex>") to its stored row.
fn resolve_net_run(
    db: db_module.Db,
    arena: Allocator,
    address: []const u8,
) nets.store.Error!?ResolvedNetRun {
    assert(std.mem.startsWith(u8, address, NET_PREFIX));
    const stripped = address[NET_PREFIX.len..];
    if (try nets.store.get_run(db, arena, stripped)) |summary| {
        return .{ .id = stripped, .summary = summary };
    }
    if (try nets.store.get_run(db, arena, address)) |summary| {
        return .{ .id = address, .summary = summary };
    }
    return null;
}

/// The state of net run `address` ("net_<run>"); null: no such run. wait{} reads it each slice.
pub fn net_state(
    coordinator: *Coordinator,
    arena: Allocator,
    address: []const u8,
) nets.store.Error!?nets.store.RunState {
    assert(std.mem.startsWith(u8, address, NET_PREFIX));
    const found = try resolve_net_run(coordinator.db, arena, address) orelse return null;
    return found.summary.state;
}

/// worker{id="net_<run>", cancel?}: the status of a net run (places, open ops, last error),
/// or with cancel its stop. Only the caller that started the run cancels it.
pub fn net_worker(
    coordinator: *Coordinator,
    arena: Allocator,
    address: []const u8,
    cancel: bool,
) Allocator.Error!Result {
    assert(std.mem.startsWith(u8, address, NET_PREFIX));
    return coordinator.net_worker_run(arena, address, cancel) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .text = try arena.print("worker failed: {t}", .{err}), .failed = true },
    };
}

fn net_worker_run(
    coordinator: *Coordinator,
    arena: Allocator,
    address: []const u8,
    cancel: bool,
) nets.engine.Error!Result {
    const found = try resolve_net_run(coordinator.db, arena, address) orelse return .{
        .text = try arena.print("worker: no net run {s}", .{address[NET_PREFIX.len..]}),
        .failed = true,
    };
    const id = found.id;
    const summary = found.summary;
    if (cancel) {
        if (!std.mem.eql(u8, summary.owner, coordinator.caller.id)) return .{
            .text = try arena.print("worker cancel: {s} is not a run you started", .{address}),
            .failed = true,
        };
        const author = coordinator.caller.id;
        const now = coordinator.clock.wall_ms();
        var claim = try nets.store.claim_run(coordinator.db, id, now) orelse return .{
            .text = try arena.print(
                "worker cancel: the net run {s} is busy; try again",
                .{id},
            ),
            .failed = true,
        };
        defer claim.release();
        var initial = try nets.engine.recover(arena, coordinator.db, id);
        defer initial.deinit(arena);
        try nets.handlers.cancel_open_workers(arena, coordinator, &initial);
        var run = try nets.engine.recover(arena, coordinator.db, id);
        defer run.deinit(arena);
        const stopped = try nets.engine.control(
            &run,
            arena,
            coordinator.db,
            .stop,
            author,
            coordinator.clock.wall_ms(),
        );
        if (!stopped) return .{
            .text = try arena.print(
                "worker cancel: the net run {s} is {t}; nothing to cancel",
                .{ id, run.state },
            ),
            .failed = true,
        };
        return .{ .text = try arena.print("Done: cancel {s}.", .{address}) };
    }
    if (try coordinator.admit_peer_run(arena, address)) |denied| return denied;
    var run = try nets.engine.recover(arena, coordinator.db, id);
    defer run.deinit(arena);
    var receipt: std.Io.Writer.Allocating = .init(arena);
    try net_helper.format_run_receipt(&receipt.writer, &run, null, null);
    return .{ .text = receipt.written() };
}

const NetPut = union(enum) {
    put,
    unknown,
    /// The state of the run.
    not_live: nets.store.RunState,
    /// The inbox places of the run, joined by ", "; "-" when it has none.
    no_inbox: []const u8,
    refused: []const u8,
};

fn put_net_token(
    coordinator: *Coordinator,
    arena: Allocator,
    id: []const u8,
    place: []const u8,
    text: []const u8,
) nets.engine.Error!NetPut {
    if (try nets.store.get_run(coordinator.db, arena, id) == null) return .unknown;
    var run = try nets.engine.recover(arena, coordinator.db, id);
    defer run.deinit(arena);
    var token: std.Io.Writer.Allocating = .init(arena);
    nets.blocks.write_string(&token.writer, text) catch return error.OutOfMemory;
    const now = coordinator.clock.wall_ms();
    const author = coordinator.caller.id;
    return switch (try nets.engine.put_message(
        &run,
        arena,
        arena,
        coordinator.db,
        place,
        token.written(),
        author,
        now,
    )) {
        .put => .put,
        .not_live => .{ .not_live = run.state },
        .refused => |why| .{ .refused = why },
        .no_inbox => {
            var names: std.Io.Writer.Allocating = .init(arena);
            for (run.net.places) |item| {
                if (item.inbox == null) continue;
                if (names.written().len > 0) names.writer.writeAll(", ") catch
                    return error.OutOfMemory;
                names.writer.writeAll(item.name) catch return error.OutOfMemory;
            }
            const list = if (names.written().len > 0) names.written() else "-";
            return .{ .no_inbox = list };
        },
    };
}

fn msg(coordinator: *Coordinator, arena: Allocator, args: MsgArgs) CallError!Result {
    var to = args.to;
    var asked: ?Call = null;
    // Only ymir's code posts and answers approvals: a model's mail is never one.
    if (approval_like(args.text)) return coordinator.refuse(arena, MSG_APPROVAL_REFUSED, .{});
    if (args.reply != 0) {
        asked = (try call_of(
            coordinator.db,
            arena,
            args.reply,
            coordinator.caller.id,
        )) orelse return coordinator.refuse(arena, "msg reply: no message #{d} of yours", .{args.reply});
        if (asked.?.kind == .approval) return coordinator.refuse(
            arena,
            MSG_APPROVAL_REFUSED,
            .{},
        );
        to = asked.?.sender;
    }
    if (to.len == 0) return coordinator.refuse(arena, "msg needs to= or reply=", .{});
    if (args.place.len > 0 or std.mem.startsWith(u8, to, NET_RUN_PREFIX)) {
        return coordinator.msg_net(arena, args);
    }
    if (args.request_id.len > 0 and !db_module.request_id_valid(args.request_id))
        return coordinator.refuse(arena, "msg: bad request id", .{});
    // Symbolic recipients: supervisor/parent (caller's parent), main (session root).
    if (std.meta.stringToEnum(RecipientAlias, to)) |alias| {
        to = (try resolve_alias(
            coordinator.db,
            arena,
            coordinator.caller.id,
            alias,
        )) orelse return coordinator.refuse(
            arena,
            "msg: {s} has no {t}",
            .{ coordinator.caller.id, alias },
        );
    }
    // A send to an ended child of the caller resumes it with the text (04: msg).
    if (!args.direct and !args.call and args.reply == 0 and try ended_child(
        coordinator.db,
        arena,
        to,
        coordinator.caller.id,
    )) {
        try coordinator.may_start(arena);
        const reply = try coordinator.control.request(arena, .{
            .kind = .@"resume",
            .id = to,
            .text = args.text,
        });
        if (!reply.ok) return coordinator.refuse(arena, "resume refused: {s}", .{reply.@"error"});
        // The resume line follows the text.
        const text = try arena.print(
            "{s} had ended: resumed with the message. Done: resume {s}.",
            .{ to, to },
        );
        return .{ .text = text, .details_json = try std.json.Stringify.valueAlloc(
            arena,
            .{ .resumed = to, .text = text },
            .{},
        ) };
    }
    const now = coordinator.clock.wall_ms();
    if (args.reply != 0) {
        const mail: db_module.Mail = .{
            .event_kind = .reply,
            .priority = outgoing_priority(args.urgent, .reply),
            .sender = coordinator.caller.id,
            .recipient = to,
            .text = args.text,
            .reply_to = args.reply,
            .urgent = args.urgent,
        };
        // A forwarded call: the answer goes to its writer; the forwarder gets a copy.
        var buffer: [512]u8 = undefined;
        if (try db_module.forward_get(coordinator.db, &buffer, args.reply)) |f| {
            const origin = try arena.dupe(u8, f.origin);
            const by = try arena.dupe(u8, f.by);
            var answer = mail;
            answer.recipient = origin;
            answer.reply_to = f.original;
            _ = try db_module.mail_send(coordinator.db, answer, now);
            _ = try db_module.mail_send(coordinator.db, .{
                .event_kind = .message,
                .sender = coordinator.caller.id,
                .recipient = by,
                .text = try arena.print(
                    "Answered {s}'s forwarded #{d} directly: {s}",
                    .{ who_name(origin), f.original, args.text },
                ),
                .read = true,
            }, now);
            try db_module.mail_mark(coordinator.db, args.reply);
            try db_module.mail_mark(coordinator.db, f.original);
            if (coordinator.ring) |ring| ring(origin);
            return text_result(arena, try arena.print(
                "Answered #{d} (to {s}, who wrote it; {s} has a copy).",
                .{ args.reply, who_name(origin), who_name(by) },
            ));
        }
        // An oracle answers only the calls it handles: a newer oracle owns them.
        if (coordinator.caller.role == .oracle) {
            const session = coordinator.caller.session;
            _ = (try db_module.oracle_reply(coordinator.db, mail, session, now)) orelse
                return coordinator.refuse(arena, "msg reply: routed to another handler", .{});
        } else {
            _ = try db_module.mail_send(coordinator.db, mail, now);
        }
        if (coordinator.ring) |ring| ring(to);
        // An oracle answers for main: main hears what it answered.
        if (coordinator.caller.role == .oracle) if (asked) |question| {
            const notice = try arena.print(
                ORACLE_PREFIX ++ "While you were busy, your oracle answered #{d} from {s}.\nQ: " ++
                    "{s}\nA: {s}",
                .{ args.reply, question.sender, question.text, args.text },
            );
            _ = try db_module.mail_send(coordinator.db, .{
                .event_kind = .notice,
                .sender = db_module.SENDER_YMIR,
                .recipient = coordinator.caller.id,
                .text = notice,
            }, now);
            if (coordinator.ring) |ring| ring(coordinator.caller.id);
        };
        return text_result(arena, try arena.print("Answered #{d} (to {s}).", .{ args.reply, to }));
    }
    const action = if (args.call) "call" else "send";
    const recipients = try msg_recipients(coordinator.db, arena, coordinator.caller, to);
    if (recipients.len == 0 or (args.call and recipients.len > 1)) return coordinator.refuse(
        arena,
        "msg: nobody to {s} as {s} (\"supervisor\", parent(), a live worker's id or name, " ++
            "\"*\" or an array of these)",
        .{ action, try link.quote_alloc(arena, to) },
    );
    var lines: std.Io.Writer.Allocating = .init(arena);
    var undeliverable: usize = 0;
    // A call has one recipient: its id and where it is.
    var id: i64 = 0;
    var state: []const u8 = "";
    const kind = outgoing_kind(args);
    const priority = outgoing_priority(args.urgent, kind);
    for (recipients) |recipient| {
        if (lines.written().len > 0) try lines.writer.writeByte('\n');
        // An ended recipient: undeliverable at once, kept with the reason.
        const dead = try dead_end(coordinator.db, arena, recipient);
        const mail: db_module.Mail = .{
            .event_kind = kind,
            .priority = priority,
            .sender = coordinator.caller.id,
            .recipient = recipient,
            .text = args.text,
            .call = args.call,
            .urgent = args.urgent,
            .read = dead.len > 0,
            .failed = dead,
        };
        var first = true;
        if (args.request_id.len > 0) {
            const once = try db_module.mail_send_once(coordinator.db, mail, args.request_id, now);
            id = once.id;
            first = once.first;
        } else {
            id = try db_module.mail_send(coordinator.db, mail, now);
        }
        if (dead.len > 0) {
            undeliverable += 1;
            try lines.writer.print(
                "#{d} to {s}: undeliverable: {s}.",
                .{ id, who_name(recipient), dead },
            );
            continue;
        }
        state = try recipient_wait(coordinator.db, arena, recipient);
        try lines.writer.print("#{d} to {s}: {s}.", .{ id, who_name(recipient), state });
        // A repeat of a request id rang and copied with its first send.
        if (!first) continue;
        if (coordinator.ring) |ring| ring(recipient);
        try coordinator.copy_to_supervisor(arena, recipient, id, args, now);
    }
    if (undeliverable == recipients.len) {
        return coordinator.refuse(arena, "msg {s}: {s}", .{ action, lines.written() });
    }
    if (args.call) return text_result(arena, try arena.print(
        "Call #{d} sent to {s} ({s}). Keep working: the answer comes as mail. Only if you " ++
            "cannot go on without it: {s}.",
        .{ id, who_name(recipients[0]), state, if (coordinator.in_script)
            try arena.print("wait_mail{{call={d}}}", .{id})
        else
            try arena.print("msg read id={d}", .{id}) },
    ));
    // "Sent to <names>:" comes first: the app reads the recipient from it.
    var names: std.Io.Writer.Allocating = .init(arena);
    for (recipients, 0..) |recipient, index| {
        if (index > 0) try names.writer.writeAll(", ");
        try names.writer.writeAll(who_name(recipient));
    }
    return text_result(arena, try arena.print(
        "Sent to {s}:\n{s}\nymir_msg sent shows each state later.",
        .{ names.written(), lines.written() },
    ));
}

/// A msg result: its details are its text, as each helper's result table.
fn text_result(arena: Allocator, text: []const u8) Allocator.Error!Result {
    return .{
        .text = text,
        .details_json = try std.json.Stringify.valueAlloc(arena, .{ .text = text }, .{}),
    };
}

/// Main writes to the worker of a supervisor: that supervisor gets a copy, so it is not
/// surprised. The copy joins its next request and wakes no wait.
fn copy_to_supervisor(
    coordinator: *Coordinator,
    arena: Allocator,
    recipient: []const u8,
    id: i64,
    args: MsgArgs,
    now: i64,
) CallError!void {
    const me = coordinator.caller.id;
    if (!std.mem.startsWith(u8, me, SESSION_PREFIX)) return;
    if (std.mem.startsWith(u8, recipient, SESSION_PREFIX)) return;
    const supervisor = (try parent_of(coordinator.db, arena, recipient)) orelse return;
    if (std.mem.eql(u8, supervisor, me)) return;
    _ = try db_module.mail_send(coordinator.db, .{
        .event_kind = .copy,
        .sender = db_module.SENDER_YMIR,
        .recipient = supervisor,
        .text = try arena.print(db_module.COPY_PREFIX ++ "main {s} your worker {s} (#{d}):\n{s}", .{
            if (args.call) "asked" else "wrote to",
            recipient,
            id,
            args.text,
        }),
    }, now);
    if (coordinator.ring) |ring| ring(supervisor);
}

const SESSION_PREFIX = @import("actor.zig").SESSION_PREFIX;
/// The msg recipient that names everyone in the caller's tree.
pub const EVERYONE = "*";

/// Who a msg goes to, read: "supervisor" for a session's address.
fn who_name(to: []const u8) []const u8 {
    if (std.mem.eql(u8, to, EVERYONE)) return "everyone";
    if (std.meta.stringToEnum(RecipientAlias, to)) |alias| return switch (alias) {
        .supervisor, .parent => "supervisor",
        .main => "main",
    };
    return if (std.mem.startsWith(u8, to, SESSION_PREFIX)) "supervisor" else to;
}

/// The recipients of a msg to `to` (a resolved id or `*`): `*` is the caller's session and
/// the live runs of its tree, but not the caller.
pub fn msg_recipients(
    db: db_module.Db,
    arena: Allocator,
    caller: Caller,
    to: []const u8,
) db_module.Error![]const []const u8 {
    if (!std.mem.eql(u8, to, EVERYONE)) return arena.dupe([]const u8, &.{to});
    var out: std.ArrayList([]const u8) = .empty;
    const session = try arena.print(SESSION_PREFIX ++ "{s}", .{caller.session});
    if (!std.mem.eql(u8, session, caller.id)) try out.append(arena, session);
    var statement = try db.prepare("SELECT id FROM run WHERE supervisor = ?1 AND state IN " ++
        "('queued', 'running', 'sleeping') ORDER BY created, id LIMIT ?2");
    defer statement.finalize();
    try statement.bind_text(1, caller.session);
    try statement.bind_int(2, db_module.ROWS_MAX);
    while (try statement.step()) {
        const id = statement.column_text(0);
        if (std.mem.eql(u8, id, caller.id)) continue;
        try out.append(arena, try arena.dupe(u8, id));
    }
    return out.items;
}

const RunState = struct { state: run_module.State, wait: run_module.WaitKind };

/// The state and wait of run `id`; a run with no row reads as queued.
fn run_state(db: db_module.Db, id: []const u8) db_module.Error!RunState {
    var statement = try db.prepare(
        "SELECT state, coalesce(json_extract(data, '$.wait_kind'), '') FROM run WHERE id = ?1",
    );
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return .{ .state = .queued, .wait = .none };
    return .{
        .state = std.meta.stringToEnum(run_module.State, statement.column_text(0)) orelse .queued,
        .wait = std.meta.stringToEnum(run_module.WaitKind, statement.column_text(1)) orelse .none,
    };
}

/// Why a msg to `recipient` cannot be delivered now ("": it can): its run ended. A session
/// never ends.
fn dead_end(db: db_module.Db, arena: Allocator, recipient: []const u8) CallError![]const u8 {
    if (std.mem.startsWith(u8, recipient, SESSION_PREFIX)) return "";
    const run = try run_state(db, recipient);
    if (!run.state.terminal()) return "";
    return arena.print("{s} ended ({t})", .{ recipient, run.state });
}

/// A new message's state for its sender: queued, and where its recipient is.
fn recipient_wait(db: db_module.Db, arena: Allocator, to: []const u8) CallError![]const u8 {
    if (std.mem.startsWith(u8, to, SESSION_PREFIX))
        return "queued; main gets it at its next request, or as a new turn when idle";
    const run = try run_state(db, to);
    return switch (run.state) {
        .running => arena.print("queued; {s} is running: it joins its next request", .{to}),
        .sleeping => arena.print(
            "queued; {s} sleeps (waits for {t}): it gets it when it wakes",
            .{ to, run.wait },
        ),
        else => arena.print("queued; {s} is {t}", .{ to, run.state }),
    };
}

const WAIT_DESCRIPTION = "End turn until message (arg: sender; its end wakes you too), " ++
    "reply (#id), worker (id/name), children or timer. seconds: a time limit; only when you " ++
    "must act at that time.";
const WAIT_SCHEMA = "{\"type\":\"object\",\"required\":[\"for\"],\"properties\":{\"for\":" ++
    "{\"type\":\"string\",\"enum\":[\"message\",\"reply\",\"worker\",\"children\",\"timer\"]}," ++
    "\"arg\":{\"type\":\"string\"},\"seconds\":{\"type\":\"number\"}}}";
pub const WAIT_NOT_WORKER = "wait is a worker's: a supervisor gets its workers' messages and " ++
    "ends as they come (keep working, or end your turn).";

/// A worker's checked wait: what wakes it, and its time limit in seconds (0 or less: none).
pub const TurnWait = struct {
    kind: run_module.WaitKind,
    arg: []const u8,
    seconds: f64,
};

const WaitArgs = struct { wait_for: []const u8 = "", arg: []const u8 = "", seconds: f64 = 0 };

/// The wait fields, read as the reference's typed read takes them: a field of another JSON
/// type, or input that is not an object, is not JSON; an unknown field is dropped.
fn wait_args(arena: Allocator, args_json: []const u8) error{ OutOfMemory, NotJson }!WaitArgs {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotJson,
        };
    const object = switch (value) {
        .object => |object| object,
        else => return error.NotJson,
    };
    return .{
        .wait_for = try wait_text(object.get("for")),
        .arg = try wait_text(object.get("arg")),
        .seconds = switch (object.get("seconds") orelse .null) {
            .null => 0,
            .integer => |integer| @floatFromInt(integer),
            .float => |float| float,
            .number_string => |number| std.fmt.parseFloat(f64, number) catch
                return error.NotJson,
            .string => |number| try wait_number(number),
            .bool, .array, .object => return error.NotJson,
        },
    };
}

/// Read one numeric token. The float parser also takes digit separators, hex fractions,
/// and case-insensitive special values, none of which are numeric tokens here.
fn wait_number(number: []const u8) error{NotJson}!f64 {
    const digits = if (number.len > 0 and (number[0] == '+' or number[0] == '-'))
        number[1..]
    else
        number;
    if (digits.len == 0 or std.mem.findScalar(u8, digits, '_') != null) return error.NotJson;
    if (digits[0] == '0' and digits.len > 1) {
        if (std.ascii.isDigit(digits[1])) return error.NotJson;
        if (std.ascii.toLower(digits[1]) == 'x' and
            std.mem.findAny(u8, digits[2..], ".pP") != null) return error.NotJson;
    } else if (std.ascii.isAlphabetic(digits[0])) {
        const Special = enum { NaN, Infinity };
        _ = std.meta.stringToEnum(Special, digits) orelse return error.NotJson;
    }
    return std.fmt.parseFloat(f64, number) catch error.NotJson;
}

fn wait_text(field: ?std.json.Value) error{NotJson}![]const u8 {
    return switch (field orelse .null) {
        .null => "",
        .string => |text| text,
        .bool, .integer, .float, .number_string, .array, .object => error.NotJson,
    };
}

/// Whether the caller is a worker run: a session's caller is `sup:<session>`.
pub fn worker_caller(coordinator: *const Coordinator) bool {
    return !std.mem.startsWith(u8, coordinator.caller.id, SESSION_PREFIX);
}

/// The `for` values of wait, each a kind of run_module.WaitKind.
const WaitFor = enum { message, reply, worker, children, timer };

/// wait{for, arg?, seconds?}: a worker's turn ends after this batch and its run sleeps
/// without a process until what it names comes. The texts are the reference's (wait_tool).
fn wait(coordinator: *Coordinator, arena: Allocator, args_json: []const u8) CallError!Result {
    if (!coordinator.worker_caller()) return .{ .text = WAIT_NOT_WORKER, .failed = true };
    const args = wait_args(arena, args_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => return .{ .text = "wait: the arguments are not JSON", .failed = true },
    };
    const wait_for = std.meta.stringToEnum(WaitFor, args.wait_for) orelse {
        var quoted: std.Io.Writer.Allocating = .init(arena);
        link.quote_write(&quoted.writer, args.wait_for) catch return error.OutOfMemory;
        return .{
            .text = try arena.print("wait: cannot wait for {s}", .{quoted.written()}),
            .failed = true,
        };
    };
    const kind: run_module.WaitKind = switch (wait_for) {
        .message => .message,
        .reply => .reply,
        .worker => .worker,
        .children => .children,
        .timer => .timer,
    };
    switch (wait_for) {
        .timer => if (args.seconds <= 0) {
            return .{ .text = "wait timer: how many seconds?", .failed = true };
        },
        .reply, .worker => if (args.arg.len == 0) return .{
            .text = try arena.print("wait {t}: which (arg)?", .{wait_for}),
            .failed = true,
        },
        .message, .children => {},
    }
    const turn_wait = coordinator.control.turn_wait_fn orelse
        return .{ .text = WAIT_NOT_WORKER, .failed = true };
    return turn_wait(coordinator.control.context, arena, .{
        .kind = kind,
        .arg = args.arg,
        .seconds = args.seconds,
    });
}

const ApprovalArgs = struct { id: i64, answer: []const u8, note: []const u8 = "" };

/// approval{id, answer, note?}: the caller's answer to a row that its `escalate` entry
/// handed to it. Only the row's holder answers, once.
fn approval(coordinator: *Coordinator, arena: Allocator, args: ApprovalArgs) CallError!Result {
    const given = std.meta.stringToEnum(approval_module.ModelAnswer, args.answer) orelse
        return coordinator.refuse(
            arena,
            "approval refused: answer is allow or deny, not \"{s}\"",
            .{args.answer},
        );
    const now = coordinator.clock.wall_ms();
    const answered = approval_module.answer_held(
        coordinator.db,
        now,
        args.id,
        coordinator.caller.id,
        given,
        args.note,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return coordinator.refuse(arena, "approval failed: {t}", .{err}),
    };
    if (!answered) return coordinator.refuse(
        arena,
        "approval refused: #{d} is no open item of yours",
        .{args.id},
    );
    return .{ .text = try arena.print("approval #{d}: {t}", .{ args.id, given }) };
}

pub fn query_place(coordinator: Coordinator) query_module.Place {
    return .{
        .project = coordinator.db,
        .planner = coordinator.planner_db,
        .session = coordinator.session_db,
        .caller = coordinator.caller,
        .io = coordinator.io,
        .root = coordinator.root,
        .global_settings = coordinator.global_settings,
        .tree = coordinator.tree,
        .peer_resolver = coordinator.peer_resolver,
        .project_id = coordinator.project_id,
        .backlog_project = coordinator.backlog_project,
    };
}

/// Shared peer read decision for `run_id` (a worker run or `net_<id>`).
pub fn peer_run_access(
    coordinator: Coordinator,
    arena: Allocator,
    run_id: []const u8,
) query_module.PeerError!query_module.PeerAccess {
    const place = coordinator.query_place();
    const own = try query_module.tree_id(place, run_id);
    return query_module.check_peer_read(place, arena, run_id, own);
}

/// Refuses a cross-session read of `run_id` (a worker run or `net_<id>`) when the target session
/// is locked by `cross_read`. Returns null when the caller may read it.
pub fn admit_peer_run(
    coordinator: Coordinator,
    arena: Allocator,
    run_id: []const u8,
) Allocator.Error!?Result {
    const access = coordinator.peer_run_access(arena, run_id) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        error.Canceled => return .{ .text = "worker: Canceled", .failed = true },
        else => |e| return .{
            .text = try arena.print("worker failed: {t}", .{e}),
            .failed = true,
        },
    };
    if (access == .locked) return .{
        .text = try arena.print(
            "worker: {s} is locked by its {s} settings (cross_read); " ++
                "another session cannot read it",
            .{ run_id, access.locked.name() },
        ),
        .failed = true,
    };
    return null;
}

const Call = struct { sender: []const u8, text: []const u8, kind: db_module.MailKind };

/// The call row `call_id`, if it belongs to the caller: who asked and what.
pub fn call_of(
    db: db_module.Db,
    arena: Allocator,
    call_id: i64,
    recipient: []const u8,
) db_module.Error!?Call {
    var statement = try db.prepare(
        "SELECT sender, text, " ++ db_module.MAIL_KIND_SQL ++
            " FROM mail WHERE id = ?1 AND recipient = ?2",
    );
    defer statement.finalize();
    try statement.bind_int(1, call_id);
    try statement.bind_text(2, recipient);
    if (!try statement.step()) return null;
    return .{
        .sender = try arena.dupe(u8, statement.column_text(0)),
        .text = try arena.dupe(u8, statement.column_text(1)),
        .kind = try db_module.read_mail_kind(statement.column_text(2)),
    };
}

const PARENT_CHAIN_MAX: usize = 64;

/// Resolves a symbolic recipient alias ("supervisor", "parent", "main") for `me`.
pub fn resolve_alias(
    db: db_module.Db,
    arena: Allocator,
    me: []const u8,
    alias: RecipientAlias,
) db_module.Error!?[]const u8 {
    if (std.mem.startsWith(u8, me, SESSION_PREFIX)) return null;
    return switch (alias) {
        .supervisor, .parent => parent_of(db, arena, me),
        .main => main_of(db, arena, me),
    };
}

/// The parent of run `id`; null for a session or an unknown run.
fn parent_of(db: db_module.Db, arena: Allocator, id: []const u8) db_module.Error!?[]const u8 {
    var statement = try db.prepare("SELECT parent FROM run WHERE id = ?1 AND parent <> ''");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

/// The session root of run `id`, following parent links until a session address.
fn main_of(db: db_module.Db, arena: Allocator, id: []const u8) db_module.Error!?[]const u8 {
    var cur = id;
    for (0..PARENT_CHAIN_MAX) |_| {
        const next = try parent_of(db, arena, cur) orelse return null;
        if (std.mem.startsWith(u8, next, SESSION_PREFIX)) return next;
        cur = next;
    }
    return null;
}

/// Run `id` is a child of `parent` that ended: a send to it resumes it.
fn ended_child(
    db: db_module.Db,
    arena: Allocator,
    id: []const u8,
    parent: []const u8,
) db_module.Error!bool {
    var statement = try db.prepare("SELECT data FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return false;
    const run = try Run.decode(arena, statement.column_text(0));
    return run.state.terminal() and std.mem.eql(u8, run.parent, parent);
}

/// The consultant's end as the consult result; null while it runs.
fn consult_end(
    db: db_module.Db,
    arena: Allocator,
    id: []const u8,
) (db_module.Error || std.Io.Writer.Error)!?Result {
    var statement = try db.prepare("SELECT data, answer FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    const run = try Run.decode(arena, statement.column_text(0));
    if (!run.state.terminal()) return null;
    var footer: std.Io.Writer.Allocating = .init(arena);
    try footer.writer.print(
        "[consultant {s} · {d} in · {d} cache read · {d} cache write · {d} out · ",
        .{
            run.model,
            @max(0, run.input - run.cache_read - run.cache_write),
            run.cache_read,
            run.cache_write,
            run.output,
        },
    );
    const reported = if (run.cost_reported > 0) run.cost_reported else run.cost;
    try Scheduler.cost_text(&footer.writer, reported, run.cost_estimate);
    try footer.writer.writeByte(']');
    const answer = std.mem.trim(u8, statement.column_text(1), " \t\r\n");
    if (run.state == .done and answer.len != 0)
        return .{ .text = try arena.print("{s}\n\n{s}", .{ answer, footer.written() }) };
    const why = if (run.@"error".len != 0) run.@"error" else "it gave no answer";
    return .{ .text = try arena.print(
        "consult: the consultant {s} ended {t}: {s}\n{s}",
        .{ id, run.state, why, footer.written() },
    ), .failed = true };
}

fn parse(comptime T: type, arena: Allocator, args_json: []const u8) ArgsError!T {
    const text = if (args_json.len == 0) "{}" else args_json;
    return std.json.parseFromSliceLeaky(
        T,
        arena,
        text,
        .{ .ignore_unknown_fields = false, .allocate = .alloc_always },
    );
}

/// `parse` for a tool that ignores an unknown field, as the consult tool does.
fn parse_lenient(comptime T: type, arena: Allocator, args_json: []const u8) ArgsError!T {
    const text = if (args_json.len == 0) "{}" else args_json;
    return std.json.parseFromSliceLeaky(
        T,
        arena,
        text,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    );
}

/// The worker chain of a start (`layers.worker_chain`): by the caller's policy in force,
/// else by the caller's own chain alone.
fn worker_chain(
    coordinator: *Coordinator,
    arena: Allocator,
    own: []const u8,
    diagnostics: *policy_layers.ChainDiagnostics,
) policy_layers.ChainError![]const u8 {
    if (coordinator.policy) |source| return source.chain(arena, own, diagnostics);
    const policy = try policy_layers.Policy.load(
        arena,
        &.{ null, null, null, null, coordinator.caller.policy },
        .{},
    );
    return policy_layers.worker_chain(arena, &policy, own, diagnostics);
}

/// Calls in flight in a coordination catalog at most; codemode waits for each call.
const PENDING_MAX: u32 = 8;
/// Coordination call ids carry this bit; the inner catalog's ids never do. Each catalog layer
/// has its own bit (the session catalog's test checks it).
pub const COORD_BIT: u32 = 1 << 26;

/// A tool catalog plus the coordination tools.
pub const CoordCatalog = struct {
    gpa: Allocator,
    inner: Catalog,
    coordinator: *Coordinator,
    tools: []const Tool,
    slots: [PENDING_MAX]Slot,

    const Slot = struct {
        used: bool = false,
        memory: std.heap.ArenaAllocator,
        result: Result = .{ .text = "" },
    };

    const VTABLE: Catalog.VTable = .{
        .list = list,
        .access = access,
        .start = CoordCatalog.start,
        .wait = CoordCatalog.wait,
    };

    pub fn init(
        gpa: Allocator,
        inner: Catalog,
        coordinator: *Coordinator,
    ) Allocator.Error!CoordCatalog {
        const inner_tools = inner.list();
        const all = try gpa.alloc(Tool, inner_tools.len + TOOLS.len);
        @memcpy(all[0..inner_tools.len], inner_tools);
        const coordination_tools = all[inner_tools.len..];
        @memcpy(coordination_tools, &TOOLS);
        const wait_index = @backingInt(Name.wait);
        comptime std.debug.assert(std.mem.eql(u8, TOOLS[wait_index].name, @tagName(Name.wait)));
        coordination_tools[wait_index].listed = coordinator.worker_caller();
        const form = subagent.tool_form_for_provider("");
        const subagent_index = @backingInt(Name.subagent);
        const sub_worker_index = @backingInt(Name.subagent_worker);
        const sub_reviewer_index = @backingInt(Name.subagent_reviewer);
        const sub_specialist_index = @backingInt(Name.subagent_specialist);
        coordination_tools[subagent_index].listed = form == .single;
        coordination_tools[sub_worker_index].listed = form == .per_role;
        coordination_tools[sub_reviewer_index].listed = form == .per_role;
        coordination_tools[sub_specialist_index].listed = form == .per_role;
        var out: CoordCatalog = .{
            .gpa = gpa,
            .inner = inner,
            .coordinator = coordinator,
            .tools = all,
            .slots = undefined,
        };
        for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
        return out;
    }

    pub fn deinit(coord: *CoordCatalog) void {
        for (&coord.slots) |*slot| slot.memory.deinit();
        coord.gpa.free(coord.tools);
        coord.* = undefined;
    }

    fn access(context: *anyopaque, arena: Allocator) Allocator.Error!?catalog_module.Access {
        const coord: *CoordCatalog = @ptrCast(@alignCast(context));
        return coord.inner.access(arena);
    }

    pub fn catalog(coord: *CoordCatalog) Catalog {
        return .{ .context = coord, .vtable = &VTABLE };
    }

    fn list(context: *anyopaque) []const Tool {
        const coord: *CoordCatalog = @ptrCast(@alignCast(context));
        return coord.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const coord: *CoordCatalog = @ptrCast(@alignCast(context));
        const slot_call: SlotCall = if (std.meta.stringToEnum(Name, name)) |tool|
            .{ .tool = tool }
        else if (coord.sleep_only_ms(name, args_json)) |ms|
            .{ .sleep_ms = ms }
        else {
            const id = try coord.inner.start_with(name, args_json, options, stop);
            std.debug.assert(@backingInt(id) & COORD_BIT == 0);
            return id;
        };
        for (&coord.slots, 0..) |*slot, index| {
            if (slot.used) continue;
            _ = slot.memory.reset(.retain_capacity);
            const slot_arena = slot.memory.allocator();
            coord.coordinator.stop = stop;
            defer coord.coordinator.stop = null;
            coord.coordinator.in_script = options.script;
            coord.coordinator.wait_scope = options.wait_scope;
            defer coord.coordinator.wait_scope = null;
            slot.result = if (stop.load(.acquire))
                .{ .text = "interrupted", .failed = true }
            else switch (slot_call) {
                .tool => |tool| try coord.coordinator.call(slot_arena, tool, args_json),
                .sleep_ms => |ms| try coord.coordinator.sleep(slot_arena, ms, stop),
            };
            slot.used = true;
            return @fromBackingInt(COORD_BIT | @as(u32, @intCast(index)));
        }
        return error.OutOfMemory;
    }

    /// A coordination tool, or a bash call that only sleeps: the coordination waits for it.
    const SlotCall = union(enum) { tool: Name, sleep_ms: u32 };

    /// The milliseconds of a bash call whose command only sleeps 5 s or more; else null. A
    /// call whose arguments do not parse goes to the inner catalog, which refuses it.
    fn sleep_only_ms(coord: *CoordCatalog, name: []const u8, args_json: []const u8) ?u32 {
        if (harness_catalog.kind_of(name) != .bash) return null;
        const Args = struct { command: []const u8 = "", background: bool = false };
        const parsed = std.json.parseFromSlice(Args, coord.gpa, args_json, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();
        if (parsed.value.background) return null;
        const seconds = notes_module.sleep_only_seconds(parsed.value.command) orelse return null;
        const ms_max: f64 = @floatFromInt(notes_module.SLEEP_WAIT_MS_MAX);
        return @intFromFloat(@min(seconds * std.time.ms_per_s, ms_max));
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const coord: *CoordCatalog = @ptrCast(@alignCast(context));
        const raw: u32 = @backingInt(id);
        if (raw & COORD_BIT == 0) return coord.inner.wait(id, arena);
        const slot = &coord.slots[raw & ~COORD_BIT];
        std.debug.assert(slot.used);
        slot.used = false;
        return .{
            .text = try arena.dupe(u8, slot.result.text),
            .details_json = try arena.dupe(u8, slot.result.details_json),
            .failed = slot.result.failed,
            .mail_taken = slot.result.mail_taken,
            .created_plan = slot.result.created_plan,
        };
    }
};
