//! The codemode helpers: the global functions a script calls next to `tools.NAME`. Each helper
//! has one entry in SPECS: its named fields (null: positional arguments), its usage line and
//! what it returns. The static check reads the fields; the native helpers below check the same
//! fields when they run, so both refuse the same ones. Each native helper is a built-in of the
//! evaluator, bound in `setup` as the tools and the file helpers are.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const meta = @import("../lua/meta.zig");
const json = @import("../lua/json.zig");
const catalog_module = @import("catalog.zig");
const help = @import("help.zig");
const discovery = @import("discovery.zig");
const file_helpers = @import("file_helpers.zig");
const check_items = @import("check_items.zig");
const tool_fields = @import("tool_fields.zig");
const checks_config = @import("checks_config.zig");
const SpecTests = @import("SpecTests.zig");
const test_report = @import("test_report.zig");
const test_context = @import("test_context.zig");
const lua_parsers = @import("lua_parsers.zig");
const regex_call = @import("../regex/call.zig");
const steps_lane = @import("steps_lane.zig");
const build_gate = @import("../harness/build_gate.zig");
const platform_paths = @import("../platform/paths.zig");
const red_green_mod = @import("../subagent/red_green.zig");
const git_ops = @import("../git/ops.zig");
const os_tag = @import("builtin").os.tag;

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const LuaFailure = value.Error;
const NIL = value.NIL;

pub const Helper = enum {
    // data
    pick,
    lines,
    read_lines,
    around,
    region,
    outline,
    refs,
    where,
    read_all,
    read_json,
    jsonl,
    fmt,
    signature,
    contract,
    replace_all,
    edit_files,
    // processes and checks
    check,
    tests,
    gate,
    steps,
    tail,
    wait_for,
    procs,
    disk,
    remove,
    headless,
    stacks,
    // the repository and the project's knowledge
    git,
    git_data,
    search,
    lessons,
    lesson,
    // flow
    outcome,
    // coordination (the Coordination interface)
    wait,
    subagent,
    subagent_list,
    subagent_status,
    subagent_cancel,
    subagent_wait,
    subagent_handoff,
    subagent_cleanup,
    plan,
    msg,
    query,
    changes,
    me,
    parent,
    siblings,
    db,
    transcript,
    claim,
    decision,
    done,
    deliver,
    decide,
    decisions,
    ask_user,
    consult,
    backlog,
    branch,
    request,
    workflow,
    commitment,
};

/// The global coordination helpers: each calls `Coordination.call` and is bound in globals.
pub const COORDINATION = [_]Helper{
    .wait,
    .plan,
    .msg,
    .query,
    .changes,
    .me,
    .parent,
    .siblings,
    .db,
    .transcript,
    .claim,
    .decision,
    .done,
    .deliver,
    .decide,
    .backlog,
    .branch,
    .request,
    .workflow,
    .commitment,
};

/// The `subagent.*` management helpers: bound only under `subagent.*` (not as globals).
pub const SUBAGENT_MANAGEMENT = [_]Helper{
    .subagent_list,
    .subagent_status,
    .subagent_cancel,
    .subagent_wait,
    .subagent_handoff,
    .subagent_cleanup,
};

pub fn is_coordination(helper: Helper) bool {
    for (COORDINATION) |c| {
        if (c == helper) return true;
    }
    for (SUBAGENT_MANAGEMENT) |c| {
        if (c == helper) return true;
    }
    return false;
}

pub const Spec = struct {
    /// The named fields of the argument table; null: the helper takes positional arguments.
    fields: ?[]const []const u8,
    usage: []const u8,
    returns: []const u8,
    /// Named fields the helper also takes that its usage, its refusals and its contract do
    /// not name: those texts keep the reference bytes (msg's `place`, docs/subagents.md "Inbox").
    hidden: []const []const u8 = &.{},
};

const SUBAGENT_FILTER_FIELDS = [_][]const u8{
    "ids",        "id",         "state", "match",   "plan",      "step", "merged", "has_worktree",
    "has_branch", "older_than", "tree",  "orphans", "leftovers",
};

const SUBAGENT_CLEANUP_FIELDS = SUBAGENT_FILTER_FIELDS ++ [_][]const u8{
    "filters", "dry", "expect", "discard",
};

/// The fields of git and git_data.
const GIT_FIELDS = [_][]const u8{
    "base",
    "rev",
    "range",
    "show",
    "from",
    "dir",
    "paths",
    "names",
    "hunks",
    "staged",
    "log",
    "files",
    "context",
    "blame",
    "audit",
    "symbols",
};

/// claim's usage, also its error for an argument that names no paths.
pub const CLAIM_USAGE = "claim{paths={\"src/a.odin\"}}";

pub const PICK_USAGE = "pick(r, {\"path\",\"line\"}, max?): r is a structured result, a list of " ++
    "item tables or one record";

const DECISION_FIELDS = [_][]const u8{ "what", "why", "evidence", "result", "step", "plan" };
const SUBAGENT_WAIT_USAGE = "subagent.wait{ids={\"w1\"}, seconds=30}: fields ids, mail, seconds";

pub const SPECS = std.EnumArray(Helper, Spec).init(.{
    .pick = .{
        .fields = null,
        .usage = PICK_USAGE,
        .returns = "{items, shown, total?, truncated, path?, text}",
    },
    .lines = .{
        .fields = null,
        .usage = "lines(path or text): for line, n in lines(p) do ... end",
        .returns = "an iterator of (line, n)",
    },
    .read_lines = .{
        .fields = &.{ "path", "lines" },
        .usage = "read_lines{path=\"src/a.c\", lines={12, \"40-45\"}}",
        .returns = "{path, items={{line, text}}, total, missing, text}",
    },
    .around = .{
        .fields = &.{ "path", "pattern", "before", "after", "max" },
        .usage = "around{path=\"src/a.odin\", pattern=[=[name]=], before=3, after=12, max=20}",
        .returns = "the lines around each match as text",
    },
    .region = .{
        .fields = &.{ "path", "line", "region" },
        .usage = "region{path=\"src/a.odin\", line=120}",
        .returns = "the definition around the line",
    },
    .outline = .{
        .fields = &.{ "path", "kinds" },
        .usage = "outline{path=\"src/a.odin\"}",
        .returns = "the definitions of the file",
    },
    .refs = .{
        .fields = &.{ "name", "path" },
        .usage = "refs{name=\"old_name\", path=\"src\"}",
        .returns = "{items, text, source, by_file, summary}",
    },
    .where = .{
        .fields = &.{ "text", "path", "glob", "max" },
        .usage = "where{text=\"no such file\", path=\"src\"}",
        .returns = "{items, outside, text}",
    },
    .read_all = .{ .fields = null, .usage = "read_all(path)", .returns = "the file's exact bytes" },
    .read_json = .{
        .fields = null,
        .usage = "read_json(path)",
        .returns = "the file's JSON value",
    },
    .jsonl = .{
        .fields = null,
        .usage = "jsonl(path): for v in jsonl(p) do ... end",
        .returns = "an iterator of the JSON value of each line that is not blank",
    },
    .fmt = .{
        .fields = null,
        .usage = "fmt(format, ...)",
        .returns = "string.format of the values",
    },
    .signature = .{
        .fields = null,
        .usage = "signature(name): a tool or helper name",
        .returns = "its call form as text",
    },
    .contract = .{
        .fields = null,
        .usage = "contract(name): a tool or helper name",
        .returns = "{name, fields, required, usage, returns}",
    },
    .replace_all = .{
        .fields = null,
        .usage = "replace_all{find, with, glob or paths, regex?, expect?, dry?, kinds?}",
        .returns = "{total, files, written, text}",
    },
    .edit_files = .{
        .fields = null,
        .usage = "edit_files{paths or glob, steps, expect?, dry?}",
        .returns = "{total, files, missing, written, text}",
    },
    .check = .{
        .fields = &.{"paths"},
        .usage = "check{paths={...}}",
        .returns = "ok:boolean, text:string, items",
    },
    .tests = .{
        .fields = &.{ "packages", "names", "seconds" },
        .usage = "tests{packages?, names?, seconds?}",
        .returns = "{ok, passed, failed, failures, leaks, log, text, ...}",
    },
    .gate = .{
        .fields = &.{ "seconds", "wait", "job" },
        .usage = "gate{seconds?, wait?, job?}",
        .returns = "{ok, job, state, failed?, not_run, steps, text}",
    },
    .steps = .{
        .fields = null,
        .usage = "steps{{\"build\", \"make\"}, {\"test\", \"make test\", seconds=600}, \"make " ++
            "lint\", seconds=N}",
        .returns = "{ok, failed?, not_run, steps={{name, command, ok, exit, tail}}, text}",
    },
    .tail = .{
        .fields = &.{ "path", "n", "match", "regex" },
        .usage = "tail{path=\"run.log\", n=30, match=\"ERROR\"}",
        .returns = "{items={{line, text}}, text, total?}",
    },
    .wait_for = .{
        .fields = &.{
            "path",
            "command",
            "pid",
            "job",
            "match",
            "regex",
            "seconds",
            "every",
            "fail",
            "progress",
            "idle_seconds",
            "max_seconds",
        },
        .usage = "wait_for{path=\"/tmp/run.log\", match=\"EXIT\"}",
        .returns = "{found, line?, reason, seconds, tail, text}",
    },
    .procs = .{
        .fields = &.{ "match", "regex" },
        .usage = "procs{match=\"X\"}",
        .returns = "{items={{pid, ppid, etime, rss_kb, command}}, text}",
    },
    .disk = .{
        .fields = &.{ "dir", "floor" },
        .usage = "disk{dir?, floor?}",
        .returns = "{free_gib, cache_kib?, ok, text}",
    },
    .remove = .{
        .fields = &.{ "caches", "dir" },
        .usage = "remove{caches={\"zig-cache\", \"zig-out\"}, dir?}",
        .returns = "{removed, free_gib?, job?, state?, ok?, text}",
    },
    .headless = .{
        .fields = &.{ "scripts", "seconds" },
        .usage = "headless{scripts?, seconds?}",
        .returns = "{ok, results, failures, log, text, ...}",
    },
    .stacks = .{
        .fields = &.{"pid"},
        .usage = "stacks{pid=N}",
        .returns = "the stack of a running process this agent started, as text",
    },
    .git = .{
        .fields = &GIT_FIELDS,
        .usage = "git" ++
            "{base?, rev?, range?, paths?, names?, log?, show=\"REV:PATH\", " ++
            "blame={path,from?,to?}}",
        .returns = "the git output as text",
    },
    .git_data = .{
        .fields = &GIT_FIELDS,
        .usage = "git_data{the fields of git}",
        .returns = "{text, command}",
    },
    .search = .{
        .fields = &.{ "query", "q", "text", "in", "limit", "k", "n" },
        .usage = "search{query, in?, limit?}",
        .returns = "{items, text}",
    },
    .lessons = .{
        .fields = &.{
            "about",
            "query",
            "q",
            "text",
            "file",
            "path",
            "symbol",
            "since",
            "topic",
            "limit",
            "id",
            "full",
            "items",
        },
        .usage = "lessons{about?, file?, symbol?, topic?, limit?}",
        .returns = "the lessons as text",
    },
    .lesson = .{
        .fields = &.{
            "id",
            "topic",
            "title",
            "symptom",
            "problem",
            "cause",
            "fix",
            "rule",
            "cites",
            "files",
            "paths",
            "body",
            "verified",
        },
        .usage = "lesson{topic, title?, symptom, cause, fix, cites?}",
        .returns = "the saved lesson as text",
    },
    .outcome = .{
        .fields = null,
        .usage = "outcome()",
        .returns = "the details of the last call, null without details, nil before any call",
    },
    .wait = .{
        .fields = &.{ "ids", "mail", "seconds", "call", "timeout" },
        .usage = "wait{mail=true, seconds?, call?}",
        .returns = "mail text, or nil and the text after the time",
    },
    .subagent = .{
        .fields = null,
        .usage = "subagent.<verb>{task, ...}",
        .returns = "{run, role, text}",
    },
    .subagent_list = .{
        .fields = &SUBAGENT_FILTER_FIELDS,
        .usage = "subagent.list{ids?, state?, match?, plan?, step?, merged?, has_worktree?, " ++
            "has_branch?, older_than?, tree?, orphans?, leftovers?}",
        .returns = "rows, text",
    },
    .subagent_status = .{
        .fields = &.{ "id", "activity", "brief", "minutes" },
        .usage = "subagent.status{id?, activity?, brief?, minutes?}",
        .returns = "status, activity or brief data and text",
    },
    .subagent_cancel = .{
        .fields = &.{ "id", "force", "reason" },
        .usage = "subagent.cancel{id, force?, reason?}",
        .returns = "{text}",
    },
    .subagent_wait = .{
        .fields = &.{ "ids", "mail", "seconds" },
        .usage = SUBAGENT_WAIT_USAGE,
        .returns = "the subagent status for each id, and an optional notice field",
    },
    .subagent_handoff = .{
        .fields = &.{ "id", "model", "effort", "limit", "give", "restart", "text", "name" },
        .usage = "subagent.handoff{id, model?, effort?, limit?, give?, restart?, text?}",
        .returns = "{run, text} or {text}",
    },
    .subagent_cleanup = .{
        .fields = &SUBAGENT_CLEANUP_FIELDS,
        .usage = "subagent.cleanup{ids?|filters?, dry?, expect?, discard?}",
        .returns = "{runs, text} or text",
    },
    .plan = .{
        .fields = &.{
            "title", "summary", "steps",  "step",  "state",  "brief", "who",
            "needs", "uses",    "accept", "notes", "skills", "plan",
        },
        .usage = "plan{step=N, state?, brief?} or plan{}",
        .returns = "{text}",
    },
    .msg = .{
        .fields = &.{ "to", "text", "call", "reply", "urgent" },
        .usage = "msg{to?, text, call?, reply?, urgent?}",
        .returns = "{id, state}",
    },
    .query = .{
        .fields = &.{
            "from",       "db",       "path",     "paths",     "files",
            "glob",       "lang",     "where",    "select",    "group",
            "agg",        "having",   "order",    "limit",     "offset",
            "count",      "format",   "by",       "value",     "slice",
            "full",       "with",     "continue", "cursor",    "recall",
            "queries",    "id",       "match",    "pattern",   "inside",
            "not_inside", "contains", "literal",  "captures",  "of",
            "project",    "partial",  "rev",      "range",     "base",
            "staged",     "window",   "symbol",   "from_line", "to_line",
            "callee",     "tail",     "to",       "pipe",
        },
        .usage = "query{from|continue|recall|queries, db?, path?, where?, " ++
            "select?, agg?, group?, limit?}",
        .returns = "{rows, count, more, qid, text}",
    },
    .changes = .{
        .fields = &.{ "since", "limit" },
        .usage = "changes{since?, limit?}",
        .returns = "{items, cursor, cut, text}",
    },
    .me = .{ .fields = &.{}, .usage = "me()", .returns = "this run" },
    .parent = .{ .fields = &.{}, .usage = "parent()", .returns = "the parent run" },
    .siblings = .{ .fields = &.{}, .usage = "siblings()", .returns = "the sibling runs" },
    .db = .{
        .fields = &.{ "name", "sql", "args", "limit", "schema", "project" },
        .usage = "db{name?, sql}",
        .returns = "{rows, columns, text}",
    },
    .transcript = .{
        .fields = &.{ "id", "role", "tool", "grep", "from", "last", "limit", "project" },
        .usage = "transcript{id}",
        .returns = "{messages, text}",
    },
    .claim = .{
        .fields = &.{ "paths", "priority" },
        .usage = CLAIM_USAGE,
        .returns = "true; a busy path raises",
    },
    .decision = .{
        .fields = &(DECISION_FIELDS ++ [_][]const u8{"id"}),
        .usage = "decision{what, why, evidence, result?, step?, plan?} or decision{id, result, plan?}",
        .returns = "decision id, text",
    },
    .done = .{
        .fields = &.{
            "status",           "summary",   "text",             "checks",       "issues",
            "not_checked",      "red_green", "red_green_verify", "text_changes", "cause",
            "answer",           "findings",  "open_questions",   "doc_path",     "slices",
            "decisions_needed", "verdict",   "blockers",         "notes",        "criteria",
            "rework",           "doing",     "done_since",       "next",         "cursor",
        },
        .usage = "done{status=\"pass\"|\"issues\"|\"blocked\", summary, checks?, issues?, " ++
            "not_checked?}",
        .returns = "{status, summary, checks, issues, not_checked, sha, branch, base, ahead, " ++
            "dirty, no_changes, at, line, red_green, kind, result}",
    },
    .deliver = .{
        .fields = &.{
            "verb",         "result",   "status",           "summary",   "text",
            "checks",       "issues",   "not_checked",      "red_green", "red_green_verify",
            "text_changes", "cause",    "answer",           "findings",  "open_questions",
            "doc_path",     "slices",   "decisions_needed", "verdict",   "blockers",
            "notes",        "criteria", "rework",
        },
        .usage = "deliver{verb, status=\"pass\"|\"issues\"|\"blocked\", summary, checks?, " ++
            "result?}",
        .returns = "{status, summary, checks, issues, not_checked, sha, branch, base, ahead, " ++
            "dirty, no_changes, at, line, red_green, kind, result}",
    },
    .decide = .{
        .fields = &.{ "what", "why", "evidence", "result", "step", "plan", "id" },
        .usage = "decide{what, why, evidence, result?, step?} or decide{id, result}",
        .returns = "{plan, decision, text}",
    },
    .decisions = .{
        .fields = &.{ "query", "limit", "id", "offset" },
        .usage = "decisions{query?, limit?} or decisions{id, offset?}",
        .returns = "the user's earlier answers as text",
    },
    .ask_user = .{
        .fields = &.{"questions"},
        .usage = "ask_user{questions={{question, options or kind}}}",
        .returns = "the user's answers as text",
    },
    .consult = .{
        .fields = &.{ "question", "handoff", "context", "model" },
        .usage = "consult{question, handoff?, context?, model?}",
        .returns = "the consultant's answer as text",
    },
    .backlog = .{
        .fields = &.{ "add", "kind", "id", "done", "blocked", "state", "answer" },
        .usage = "backlog{add=TEXT, kind?=\"task\"|\"question\"} or backlog{id=N, done=REF} or " ++
            "backlog{id=N, blocked=NEED}",
        .returns = "{id, state, text}",
    },
    .branch = .{
        .fields = &.{ "run", "disposition", "reason", "prune", "runs", "confirm" },
        .usage = "branch{run=ID, disposition=\"held_for_user\"|\"rejected\"|\"superseded\", " ++
            "reason=TEXT} or branch{prune=true, run?|runs?, confirm?}",
        .returns = "{run?, disposition?, pruned?, count?, deleted?, total_bytes?, " ++
            "bytes_freed?, bundles?, runs?, text}",
    },
    .request = .{
        .fields = &.{
            "text", "kind", "id", "state", "run", "rank", "done", "blocked", "decision",
        },
        .usage = "request{text=TEXT, kind?, state?, run?, rank?, decision?} or " ++
            "request{id=N, state=STATE, run?, rank?, done?, blocked?, decision?}",
        .returns = "{id, kind, state, text, run, rank, session, decision}",
    },
    .workflow = .{
        .fields = &.{ "action", "code", "path", "name", "args", "ref", "run", "inline" },
        .usage = "workflow.start{code=LUA | path=PATH, name?, args?, inline?}, " ++
            "workflow.run{code=LUA | path=PATH, name?, args?, inline?}, " ++
            "workflow.resume{ref=ID_OR_NAME}, or workflow.patch{run=ID_OR_NAME, code=LUA}",
        .returns = "{run, text}",
    },
    .commitment = .{
        .fields = &.{
            "add",    "kind",   "source", "parts", "run",    "id",    "part", "state",
            "branch", "commit", "gate",   "test",  "reason", "check", "file",
        },
        .usage = "commitment{add=TEXT, kind=KIND, source={...}, parts?, run?} or " ++
            "commitment{id=N, part?, state=STATE, ...} or commitment{check=true} or " ++
            "commitment{file={{text=, kind=, source=}, ...}}",
        .returns = "{id?, kind?, source?, state?, parts?, text, ids?, ok?, unowned_open?, " ++
            "merged_unverified?, merged_unverified_parts?, open_requests?}",
    },
});

/// The helper of a global name; null: no helper.
pub fn helper_of(name: []const u8) ?Helper {
    return std.meta.stringToEnum(Helper, name);
}

/// How long wait{} waits by default, per run or for mail.
pub const WAIT_DEFAULT_MS: i64 = 30_000;

/// The coordination calls of a server: the run, plan, mail and claim helpers. A run without
/// one (no project coordination) raises "not available in this server yet" for each helper.
pub const Coordination = struct {
    context: *anyopaque,
    /// The native wait tools belong to the same caller as this helper set.
    native_wait: bool = false,
    wait_clock: ?@import("../clock.zig").Clock = null,
    /// The caller is a subagent run: its tools.wait is the catalog wait tool, which ends the
    /// turn. The global wait{} stays the helper.
    subagent_wait: bool = false,
    /// `stop` is the host's stop flag; the deadline is in milliseconds of the awake clock.
    call: *const fn (
        context: *anyopaque,
        arena: Allocator,
        helper: Helper,
        args_json: []const u8,
        stop: *const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) Allocator.Error!catalog_module.Result,
    /// Record completed runner calls for a subagent report.
    test_record: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        record: @import("../subagent/red_green.zig").Record,
    ) Allocator.Error!void = null,
    /// The caller's current absolute claim patterns; null result means the read failed.
    claims: ?*const fn (*anyopaque, Allocator) Allocator.Error!?[]const []const u8 = null,
    /// The subagent run's merge base (wt_base); empty when unknown.
    base: ?*const fn (*anyopaque, Allocator) Allocator.Error![]const u8 = null,
    /// Open an inline stage for a main/oracle caller on subagent.<verb>{inline=true}.
    inline_stage_open: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        kind: @import("../subagent/run.zig").TaskKind,
    ) Allocator.Error!?[]const u8 = null,
};

// ---- the native helpers

/// The items pick keeps when no max is given.
const PICK_MAX: i64 = 200;
/// The most lines one read_lines call gives.
const READ_LINES_MAX: i64 = 400;
/// The longest wait of wait_for, in seconds.
const WAIT_S_MAX: i64 = 3600;
/// The most processes procs gives.
const PROCS_MAX: usize = 2000;
/// The most lines tail gives.
const TAIL_MAX: i64 = 2000;
/// The output lines steps keeps of each step.
const STEP_TAIL_LINES: usize = 20;
/// The lines of a failed step's tail in the steps text.
const STEP_DETAIL_LINES: usize = 15;
/// The default time limit of a tests{} run without one, in seconds.
pub const TESTS_TIMEOUT_S: i64 = 1800;
/// The default time limit of a headless{} run without one, in seconds.
const HEADLESS_TIMEOUT_S: i64 = 900;
/// The bytes of a failure's message and log excerpt in a tests{} result.
const EXCERPT_BYTES_MAX: usize = 1200;

/// The most named fields of one helper.
const FIELDS_MAX = 56;

comptime {
    for (std.enums.values(Helper)) |helper| {
        if (SPECS.get(helper).fields) |fields| {
            assert(fields.len + SPECS.get(helper).hidden.len <= FIELDS_MAX);
        } else {
            assert(SPECS.get(helper).hidden.len == 0);
        }
    }
}

/// The named fields of each helper and `expect`, the field of every call, for one lookup.
const FIELD_SETS = blk: {
    @setEvalBranchQuota(20_000);
    var sets = std.EnumArray(Helper, std.StaticStringMap(void)).initUndefined();
    for (std.enums.values(Helper)) |helper| {
        // History has its own argument form but must also pass the literal-call check.
        const fields: []const []const u8 = switch (helper) {
            .git, .git_data => &(GIT_FIELDS ++ .{"history"}),
            else => ACCEPTED.get(helper),
        };
        var pairs: [fields.len + 1]struct { []const u8 } = undefined;
        pairs[0] = .{"expect"};
        for (fields, 1..) |field, position| pairs[position] = .{field};
        sets.set(helper, .initComptime(pairs));
    }
    const final = sets;
    break :blk final;
};

/// The named fields that each helper takes: its fields, then its hidden fields.
const ACCEPTED = blk: {
    var accepted = std.EnumArray(Helper, []const []const u8).initFill(&.{});
    for (std.enums.values(Helper)) |helper| {
        const spec = SPECS.get(helper);
        const fields = spec.fields orelse continue;
        accepted.set(helper, fields ++ spec.hidden);
    }
    const final = accepted;
    break :blk final;
};

/// A key the named argument table of the helper may hold: one of its fields, or `expect`.
pub fn is_field(helper: Helper, key: []const u8) bool {
    return FIELD_SETS.get(helper).has(key);
}

const GitAlias = enum { cwd, show };

/// A key the helper takes as one of its fields when that field is not given: cwd= is dir= of
/// git and git_data.
pub fn is_alias(helper: Helper, key: []const u8) bool {
    return switch (helper) {
        .git, .git_data => std.meta.stringToEnum(GitAlias, key) == .cwd,
        else => false,
    };
}

/// The fields of a helper as text, "path, lines".
const FIELD_TEXT = blk: {
    var texts = std.EnumArray(Helper, []const u8).initFill("");
    for (std.enums.values(Helper)) |helper| {
        const fields = SPECS.get(helper).fields orelse continue;
        var text: []const u8 = "";
        for (fields, 0..) |field, i| text = text ++ (if (i > 0) ", " else "") ++ field;
        texts.set(helper, text);
    }
    const final = texts;
    break :blk final;
};

/// The read of a file's exact bytes, as read_all makes it.
pub const ReadFile = *const fn (ev: *Eval, path: []const u8) LuaFailure!file_helpers.Read;

/// One raw page of a file, as lines and jsonl read it: whole lines with their line ends, and the
/// first line of the next page and the byte where it starts (next 0: the file ends here), or
/// binary, or why it cannot be read.
pub const Page = struct {
    content: []const u8 = "",
    next: i64 = 0,
    next_byte: i64 = 0,
    binary: bool = false,
    err: []const u8 = "",
};
/// The read of the page that starts at line `first`; `byte` > 0 is where that line starts.
pub const ReadPage = *const fn (ev: *Eval, path: []const u8, first: i64, byte: i64) LuaFailure!Page;
/// Puts the helper's own call in the guide's record in place of the last `replaced` bash calls
/// it made: the guide reads a tests{} or gate{} call with its report, not the bash calls that
/// ran its command and looked at its job.
pub const Amend = *const fn (
    ev: *Eval,
    replaced: u32,
    name: []const u8,
    args_json: []const u8,
    text: []const u8,
    failed: bool,
) LuaFailure!void;
/// The outcome pieces' note at the end of a tests{} or headless{} report text, for a report
/// that passed (`ok`) or not; `places`: the PATH:LINE lines of its failures, then its text.
/// Empty: no note.
pub const OutcomeNote = *const fn (
    ev: *Eval,
    ok: bool,
    places: []const u8,
) LuaFailure![]const u8;
/// Raises the failure of a catalog call a helper made as the script's tool error: the report
/// names the tool and the call, as for a plain tools.NAME call that failed.
/// read and test_run: a lookup the helper did itself; test_run_call: a failed test_run call of
/// the catalog, whose call row is already recorded.
pub const ToolErrorSource = enum { read, test_run, test_run_call };
pub const ToolError = *const fn (ev: *Eval, source: ToolErrorSource, text: []const u8) LuaFailure;

/// Runs a helper's tool call with its origin, not as a direct call of the script.
const HelperBash = *const fn (
    ev: *Eval,
    bash: Value,
    args: []const Value,
    purpose: catalog_module.BashPurpose,
) LuaFailure![]const Value;

/// What the native helpers reach: the script's tools table, the catalog's tools, the read of a
/// file's exact bytes and re.find. One per run, in the run arena; each helper holds it as its
/// built-in state.
const Context = struct {
    /// The catalog tools by name, the unlisted ones too: the helpers call them here.
    tools: TableId,
    catalog: []const catalog_module.Tool,
    read_file: ReadFile,
    read_page: ReadPage,
    tool_error: ToolError,
    helper_bash: HelperBash,
    re_find: Value,
    /// The checks config of the last tests{}, headless{}, steps{} or gate{} call: each one reads
    /// the checks.json files again.
    checks: checks_config.Config,
    /// Where a gate runner step writes its log; "": nowhere (codemode.Options.log_dir).
    log_dir: []const u8,
    /// The session's speculative tests{}; null: none (codemode.Options.spec).
    spec: ?SpecTests.Link,
    /// The project folder of the frames of a failure's log; "": the frames stay out.
    root: []const u8,
    /// Io for filesystem checks (e.g. `dir` validation on steps{}); null in pure-fake tests.
    io: ?std.Io,
    /// The warm shell's PATH (from codemode.Options.env); "" when absent.
    path_env: []const u8,
    /// The session's HOME (or USERPROFILE on Windows) from codemode.Options.env; "" when absent.
    home_env: []const u8,
    /// Optional policy gate for per-step pre-admission in background steps{wait=N}.
    gate: ?@import("codemode.zig").Gate,
    /// Null: the guide has no record of the calls.
    amend: ?Amend,
    /// Null: the reports of tests{} and headless{} get no outcome note.
    outcome_note: ?OutcomeNote,
    /// search{}, lessons{} and lesson{} call it; null: they raise "not available in this
    /// server yet".
    coordination: ?Coordination,
    git_finder: ?GitFinder,
    stop: *const std.atomic.Value(bool),
    /// The session's signature() and contract() dedup; null: every lookup is full.
    discovery: ?discovery.Link = null,
};

/// The native function of each helper; null: the helper is bound elsewhere (the file helpers,
/// outcome and fmt by the codemode run and the string library, the coordination helpers by the
/// Coordination interface).
const NATIVES = std.EnumArray(Helper, ?value.Builtin).init(.{
    .pick = lua_pick,
    .lines = lua_lines,
    .read_lines = lua_read_lines,
    .around = lua_around,
    .region = lua_region,
    .outline = lua_outline,
    .refs = lua_refs,
    .where = lua_where,
    .read_all = null,
    .read_json = null,
    .jsonl = lua_jsonl,
    .fmt = null,
    .signature = lua_signature,
    .contract = lua_contract,
    .replace_all = null,
    .edit_files = null,
    .check = lua_check,
    .tests = lua_tests,
    .gate = lua_gate,
    .steps = lua_steps,
    .tail = lua_tail,
    .wait_for = lua_wait_for,
    .procs = lua_procs,
    .disk = lua_disk,
    .remove = lua_remove,
    .headless = lua_headless,
    .stacks = lua_stacks,
    .git = lua_git,
    .git_data = lua_git,
    .search = lua_search,
    .lessons = lua_lessons,
    .lesson = lua_lesson,
    .outcome = null,
    .wait = null,
    .subagent = null,
    .subagent_list = null,
    .subagent_status = null,
    .subagent_cancel = null,
    .subagent_wait = null,
    .subagent_handoff = null,
    .subagent_cleanup = null,
    .plan = null,
    .msg = null,
    .query = null,
    .changes = null,
    .me = null,
    .parent = null,
    .siblings = null,
    .db = null,
    .transcript = null,
    .claim = null,
    .decision = null,
    .done = null,
    .deliver = null,
    .decide = null,
    .decisions = null,
    .ask_user = null,
    .consult = null,
    .backlog = null,
    .branch = null,
    .request = null,
    .workflow = null,
    .commitment = null,
});

/// Binds the native helpers as globals over `tools` (the script's tools table), then sets
/// `tools.NAME` to the global helper of each helper name that no catalog tool has. Call it after
/// the other helpers are bound.
pub fn setup(
    ev: *Eval,
    tools: TableId,
    helper_tools: TableId,
    catalog_tools: []const catalog_module.Tool,
    read_file: ReadFile,
    read_page: ReadPage,
    tool_error: ToolError,
    helper_bash: HelperBash,
    amend: ?Amend,
    outcome_note: ?OutcomeNote,
    with_catalog: bool,
    checks: checks_config.Config,
    log_dir: []const u8,
    spec: ?SpecTests.Link,
    root: []const u8,
    io: ?std.Io,
    path_env: []const u8,
    home_env: []const u8,
    gate: ?@import("codemode.zig").Gate,
    coordination: ?Coordination,
    git_finder: ?GitFinder,
    stop: *const std.atomic.Value(bool),
) LuaFailure!void {
    const context = try ev.arena.create(Context);
    const re = value.raw_get_str(&ev.o, ev.globals, "re");
    context.* = .{
        .tools = helper_tools,
        .catalog = catalog_tools,
        .read_file = read_file,
        .read_page = read_page,
        .tool_error = tool_error,
        .helper_bash = helper_bash,
        .re_find = if (re.kind == .table) value.raw_get_str(&ev.o, re.u.t, "find") else NIL,
        .checks = checks,
        .log_dir = log_dir,
        .spec = spec,
        .root = root,
        .io = io,
        .path_env = path_env,
        .home_env = home_env,
        .gate = gate,
        .amend = amend,
        .outcome_note = outcome_note,
        .coordination = coordination,
        .git_finder = git_finder,
        .stop = stop,
    };
    for (std.enums.values(Helper)) |helper| {
        const native = NATIVES.get(helper) orelse continue;
        const f = try lib.builtin(ev, @tagName(helper), native);
        const index = @backingInt(f.u.func);
        const vals = try ev.arena.alloc(Value, 1);
        vals[0] = value.int_value(@backingInt(helper));
        ev.o.natives.items(.vals)[ev.o.native_index(index)] = vals;
        ev.o.natives.items(.state)[ev.o.native_index(index)] = context;
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, @tagName(helper), f);
    }
    // Bind the callable `git` table: `git{...}` via `__call` + typed `git.<verb>{...}` methods.
    {
        const git_fn = value.raw_get_str(&ev.o, ev.globals, "git");
        const git_tbl = try value.new_table(&ev.o, ev.arena, 0, .none);
        const mt = try value.new_table(&ev.o, ev.arena, 0, .none);
        const call_fn = try lib.builtin(ev, "git", lua_git_call);
        const call_vals = try ev.arena.alloc(Value, 1);
        call_vals[0] = git_fn;
        ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(call_fn.u.func))] = call_vals;
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(call_fn.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, mt, "__call", call_fn);
        ev.o.tables.items(.mt)[@backingInt(git_tbl)] = mt;
        for (std.enums.values(git_ops.Verb)) |verb| {
            const vname = try ev.arena.print("git.{s}", .{verb.name()});
            const vf = try lib.builtin(ev, vname, lua_git_verb);
            const vvals = try ev.arena.alloc(Value, 1);
            vvals[0] = value.int_value(@backingInt(verb));
            ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(vf.u.func))] = vvals;
            ev.o.natives.items(.state)[ev.o.native_index(@backingInt(vf.u.func))] = context;
            try value.raw_set_str(&ev.o, ev.arena, git_tbl, verb.name(), vf);
        }
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, "git", value.table_value(git_tbl));
    }
    // Bind the workflow namespace table: `workflow.run`, `.start`, `.resume`, `.patch`.
    {
        const wf_tbl = try value.new_table(&ev.o, ev.arena, 0, .none);
        const wf_start = try lib.builtin(ev, "workflow.start", lua_workflow_start);
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(wf_start.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, wf_tbl, "start", wf_start);
        const wf_run = try lib.builtin(ev, "workflow.run", lua_workflow_run);
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(wf_run.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, wf_tbl, "run", wf_run);
        const wf_res = try lib.builtin(ev, "workflow.resume", lua_workflow_resume);
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(wf_res.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, wf_tbl, "resume", wf_res);
        const wf_patch = try lib.builtin(ev, "workflow.patch", lua_workflow_patch);
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(wf_patch.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, wf_tbl, "patch", wf_patch);
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, "workflow", value.table_value(wf_tbl));
    }
    // The file facts helpers: globals with the helpers' context, outside the Helper set.
    const facts = [_]struct { []const u8, value.Builtin }{
        .{ "stat", lua_stat },
        .{ "disk_free", lua_disk_free },
    };
    for (facts) |entry| {
        const f = try lib.builtin(ev, entry[0], entry[1]);
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(f.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, entry[0], f);
    }
    for (TOOL_ALIASES) |name| {
        if (value.raw_get_str(&ev.o, tools, name).kind != .nil) continue;
        const global = value.raw_get_str(&ev.o, ev.globals, name);
        if (global.kind == .function or global.kind == .table) {
            try value.raw_set_str(&ev.o, ev.arena, tools, name, global);
        }
    }
    try catalog_globals(ev, catalog_tools, with_catalog);
}

/// A kept run goes on in a later call (codemode resume): the helpers' context takes that call's
/// tools and settings, since the ones `setup` got ended with the call that made the run.
pub fn rebind(
    ev: *Eval,
    catalog_tools: []const catalog_module.Tool,
    checks: checks_config.Config,
    log_dir: []const u8,
    root: []const u8,
    io: ?std.Io,
    path_env: []const u8,
    home_env: []const u8,
    gate: ?@import("codemode.zig").Gate,
    coordination: ?Coordination,
    git_finder: ?GitFinder,
    stop: *const std.atomic.Value(bool),
) void {
    const states = ev.o.natives.items(.state);
    const builtins = ev.o.natives.items(.builtin);
    // All helpers share one context: the first helper native has it.
    for (states, builtins) |state, builtin| {
        const pointer = state orelse continue;
        if (!is_helper_native(builtin)) continue;
        const context: *Context = @ptrCast(@alignCast(pointer));
        context.catalog = catalog_tools;
        context.checks = checks;
        context.log_dir = log_dir;
        context.root = root;
        context.io = io;
        context.path_env = path_env;
        context.home_env = home_env;
        context.gate = gate;
        context.coordination = coordination;
        context.git_finder = git_finder;
        context.stop = stop;
        return;
    }
}

/// Gives the helpers' context the session's signature() and contract() dedup of this run.
pub fn bind_discovery(ev: *Eval, link: ?discovery.Link) void {
    const states = ev.o.natives.items(.state);
    const builtins = ev.o.natives.items(.builtin);
    for (states, builtins) |state, builtin| {
        const pointer = state orelse continue;
        if (!is_helper_native(builtin)) continue;
        const context: *Context = @ptrCast(@alignCast(pointer));
        context.discovery = link;
        return;
    }
}

fn is_helper_native(builtin: value.Builtin) bool {
    if (builtin == lua_workflow_run or builtin == lua_workflow_start or
        builtin == lua_workflow_resume or builtin == lua_workflow_patch or
        builtin == lua_git_call or builtin == lua_git_verb) return true;
    for (std.enums.values(Helper)) |helper| {
        const native = NATIVES.get(helper) orelse continue;
        if (native == builtin) return true;
    }
    return false;
}

const WorkflowAction = @import("../workflow/root.zig").WorkflowAction;

fn lua_workflow_run(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_workflow_action(ev, args, f, .run);
}

fn lua_workflow_start(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_workflow_action(ev, args, f, .start);
}

fn lua_workflow_resume(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_workflow_action(ev, args, f, .@"resume");
}

fn lua_workflow_patch(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_workflow_action(ev, args, f, .patch);
}

fn lua_workflow_action(
    ev: *Eval,
    args: []const Value,
    f: FuncId,
    action: WorkflowAction,
) LuaFailure![]const Value {
    const context: *Context = @ptrCast(@alignCast(
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(f))].?,
    ));
    const link = context.coordination orelse return eval.throw(
        ev,
        "workflow: not available in this server yet",
    );
    const fn_name = switch (action) {
        .run => "workflow.run",
        .start => "workflow.start",
        .@"resume" => "workflow.resume",
        .patch => "workflow.patch",
    };
    const tbl = try lib.check_table(ev, args, 0, fn_name);
    const req_tbl = try value.new_table(&ev.o, ev.arena, 0, .none);
    const act_val = try value.str_copy(&ev.o, ev.arena, @tagName(action));
    try value.raw_set_str(&ev.o, ev.arena, req_tbl, "action", act_val);
    var it: json.Entries = .{};
    while (it.next(&ev.o, tbl)) |entry| {
        try value.raw_set(&ev.o, ev.arena, req_tbl, entry.k, entry.v);
    }
    const args_json = try ev.arena.dupe(
        u8,
        try json.encode(ev, &.{value.table_value(req_tbl)}),
    );
    // C18: a computed argument meets the gate here; a literal one met it before the script ran.
    if (try codemode.gate_check(ev, "workflow", args_json)) |why| return eval.throw(ev, why);
    const r = try link.call(link.context, ev.arena, .workflow, args_json, context.stop, null);
    if (r.failed) return eval.throw(ev, r.text);
    if (r.details_json.len == 0) {
        return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, r.text));
    }
    const decoded = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, r.details_json));
    return lib.ret1(ev, decoded);
}

/// The helpers that `tools.NAME` also names when no tool has the name.
const TOOL_ALIASES = [_][]const u8{
    "lessons",    "lesson",  "steps",      "gate",      "pick",     "read_lines",
    "decision",   "claim",   "check",      "around",    "outline",  "region",
    "refs",       "where",   "read_all",   "read_json", "jsonl",    "replace_all",
    "edit_files", "search",  "me",         "parent",    "siblings", "db",
    "query",      "changes", "transcript", "tests",     "headless", "git",
    "git_data",   "stacks",  "tail",       "wait_for",  "procs",    "store",
    "load",
};

/// TOOL_CATALOG's strict: the coordination tools whose schema lists every field.
const StrictTool = enum { msg, plan, claim, read_link, decisions };

/// ALL_TOOLS: the names of the tools a script may call, in catalog order. TOOL_CATALOG (when
/// `with_catalog`: the script names it): one table per listed catalog tool, {name, description,
/// schema, nested, reason, strict, fields}, its schema decoded once for the run.
fn catalog_globals(
    ev: *Eval,
    catalog_tools: []const catalog_module.Tool,
    with_catalog: bool,
) LuaFailure!void {
    const all = try new_list(ev);
    var n: i64 = 0;
    for (catalog_tools) |t| {
        if (!t.listed) continue;
        if (t.nested_refusal != null) continue;
        n += 1;
        try set_at(ev, all, n, try value.str_copy(&ev.o, ev.arena, t.name));
    }
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "ALL_TOOLS", value.table_value(all));
    if (!with_catalog) return;
    const list = try new_list(ev);
    var count: i64 = 0;
    for (catalog_tools) |t| {
        if (!t.listed) continue;
        count += 1;
        const row = try new_table(ev);
        try put_text(ev, row, "name", t.name);
        try put_text(ev, row, "description", t.description);
        const schema_json = try value.str_copy(&ev.o, ev.arena, t.schema_json);
        const schema = switch (try json.decode_text(ev, schema_json, schema_json.n)) {
            .ok => |v| v,
            .err => NIL,
        };
        try put(ev, row, "schema", schema);
        try put(ev, row, "nested", bool_value(t.nested_refusal == null));
        try put_text(ev, row, "reason", t.nested_refusal orelse "");
        const strict = std.meta.stringToEnum(StrictTool, t.name) != null;
        try put(ev, row, "strict", bool_value(strict));
        // A native file tool checks its fields before the call; scout checks its own.
        const native = @import("../harness/catalog.zig").kind_of(t.name) != null;
        try put(ev, row, "fields", bool_value(native));
        try set_at(ev, list, count, value.table_value(row));
    }
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "TOOL_CATALOG", value.table_value(list));
}

/// read_all's error for a path that is the last line of a tools.bash result.
/// A path argument as an error shows it: the text, or "nil" or the type of a value that is
/// no string.
pub fn path_shown(ev: *const Eval, v: Value) []const u8 {
    return switch (v.kind) {
        .string => value.as_str(&ev.o, v),
        else => value.type_name(v),
    };
}

pub fn exit_line_text(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return arena.print(
        "read_all({s}): this is the last line of a tools.bash result (its exit and time), not a " ++
            "path: skip lines that start with \"[exit \"",
        .{path},
    );
}

/// The table of named arguments of a helper: every key is one of its fields (or expect). A key that
/// is a typo of a field not given is taken as that field (pth as path), in a copy; the other
/// keys are the problems of one error, as the field check of a tool call names them.
pub fn check_named(ev: *Eval, helper: Helper, t: Value, from_lua: bool) LuaFailure!TableId {
    return (try check_named_noted(ev, helper, t, from_lua)).table;
}

/// A helper's named arguments after `check_named`, and the note of the typos it took:
/// "(took qeury as query)", the form of a tool call's note; "" when it took none.
const NamedFields = struct { table: TableId, note: []const u8 = "" };

fn check_named_noted(ev: *Eval, helper: Helper, t: Value, from_lua: bool) LuaFailure!NamedFields {
    return check_named_form(ev, helper, t, from_lua, .{
        .fields = ACCEPTED.get(helper),
        .field_text = FIELD_TEXT.get(helper),
    });
}

/// These helpers send only known fields and report dropped fields.
pub fn ignores_unknown(helper: Helper) bool {
    return switch (helper) {
        .search, .lessons, .lesson => true,
        else => false,
    };
}

const NamedForm = struct {
    fields: []const []const u8,
    field_text: []const u8,
    required: ?[]const Required = null,
    custom_fields: bool = false,
};

fn check_named_form(
    ev: *Eval,
    helper: Helper,
    t: Value,
    from_lua: bool,
    form: NamedForm,
) LuaFailure!NamedFields {
    const fields = form.fields;
    if (!is_table(ev, t)) return fail_at(
        ev,
        helper,
        from_lua,
        "{s}{{...}}: give a table with fields {s}",
        .{ @tagName(helper), form.field_text },
    );
    var unknown: [FIELDS_MAX][]const u8 = undefined;
    var unknown_count: usize = 0;
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) {
            return fail_at(
                ev,
                helper,
                from_lua,
                "{s}: every argument needs a name, as in {{{s}=...}}; fields: {s}",
                .{ @tagName(helper), fields[0], form.field_text },
            );
        }
        const k = value.as_str(&ev.o, next.k);
        const known = if (form.custom_fields) named: {
            if (std.mem.eql(u8, k, "expect")) break :named true;
            for (fields) |field| {
                if (std.mem.eql(u8, k, field)) break :named true;
            }
            break :named false;
        } else is_field(helper, k);
        if (known) continue;
        if (unknown_count == FIELDS_MAX) return fail_at(
            ev,
            helper,
            from_lua,
            "{s}: more than {d} unknown fields; fields: {s}",
            .{ @tagName(helper), FIELDS_MAX, form.field_text },
        );
        unknown[unknown_count] = try ev.arena.dupe(u8, k);
        unknown_count += 1;
    }
    std.mem.sort([]const u8, unknown[0..unknown_count], {}, text_less);
    var taken: [FIELDS_MAX]struct { key: []const u8, field: []const u8 } = undefined;
    var taken_count: usize = 0;
    var problems: std.ArrayList([]const u8) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    const lenient = ignores_unknown(helper);
    for (unknown[0..unknown_count]) |k| {
        const field = tool_fields.typo_of(k, fields, &.{}, !lenient);
        const given = field.len > 0 and (get(ev, t.u.t, field).kind != .nil or for (
            taken[0..taken_count],
        ) |x| {
            if (std.mem.eql(u8, x.field, field)) break true;
        } else false);
        if (field.len > 0 and !given) {
            taken[taken_count] = .{ .key = k, .field = field };
            taken_count += 1;
        } else if (lenient and field.len == 0) {
            try ignored.append(ev.arena, k);
        } else if (field.len > 0) {
            try problems.append(
                ev.arena,
                try ev.arena.print(
                    "unknown field {s} (did you mean {s}? it is given too)",
                    .{ k, field },
                ),
            );
        } else {
            try problems.append(ev.arena, try ev.arena.print("unknown field {s}", .{k}));
        }
    }
    for (form.required orelse required_of(ev, helper, t.u.t)) |required| {
        const given = get(ev, t.u.t, required.field).kind != .nil or for (
            taken[0..taken_count],
        ) |x| {
            if (std.mem.eql(u8, x.field, required.field)) break true;
        } else false;
        if (given) continue;
        try problems.append(ev.arena, if (required.choice.len > 0)
            try ev.arena.print("{s} is required ({s})", .{ required.field, required.choice })
        else
            try ev.arena.print("{s} is required", .{required.field}));
    }
    if (problems.items.len > 0) {
        const joined = try std.mem.join(ev.arena, "; ", problems.items);
        return fail_at(
            ev,
            helper,
            from_lua,
            "{s}: {s}; fields: {s}",
            .{ @tagName(helper), joined, form.field_text },
        );
    }
    if (taken_count == 0 and ignored.items.len == 0) return .{ .table = t.u.t };
    const copy = try new_table(ev);
    key = NIL;
    while (value.table_next(&ev.o, t.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = value.as_str(&ev.o, next.k);
        for (ignored.items) |field| {
            if (std.mem.eql(u8, k, field)) break;
        } else {
            const name_of = for (taken[0..taken_count]) |x| {
                if (std.mem.eql(u8, x.key, k)) break x.field;
            } else k;
            try put(ev, copy, name_of, next.v);
        }
    }
    var took: std.ArrayList([]const u8) = .empty;
    for (taken[0..taken_count]) |x| try took.append(
        ev.arena,
        try ev.arena.print("{s} as {s}", .{ x.key, x.field }),
    );
    const taken_note = if (took.items.len > 0)
        try ev.arena.print("(took {s})", .{try std.mem.join(ev.arena, ", ", took.items)})
    else
        "";
    if (ignored.items.len == 0) return .{ .table = copy, .note = taken_note };
    return .{
        .table = copy,
        .note = try ev.arena.print("{s}{s}(ignored unknown field{s} {s}; fields: {s})", .{
            taken_note,
            if (taken_note.len > 0) "\n" else "",
            if (ignored.items.len > 1) "s" else "",
            try std.mem.join(ev.arena, ", ", ignored.items),
            form.field_text,
        }),
    };
}

/// A field a helper cannot run without; `choice` names what it takes.
const Required = struct { field: []const u8, choice: []const u8 = "" };

/// The fields the helper needs, each named in the error of the field check when not given.
fn required_of(ev: *Eval, helper: Helper, t: TableId) []const Required {
    return switch (helper) {
        .read_lines => &.{ .{ .field = "path" }, .{ .field = "lines" } },
        .msg => &.{.{ .field = "text" }},
        .query => if (get(ev, t, "continue").kind != .nil or
            get(ev, t, "recall").kind != .nil or
            get(ev, t, "queries").kind != .nil)
            &.{}
        else
            &.{.{ .field = "from", .choice = "entity/table/qid, or continue=/recall=/queries=" }},
        .done => &.{.{ .field = "status" }},
        .deliver => &.{.{ .field = "verb" }},
        // schema=true lists the tables and needs no query.
        .db => if (value.truthy(get(ev, t, "schema")))
            &.{}
        else
            &.{.{ .field = "sql", .choice = "one SELECT, or schema=true" }},
        else => &.{},
    };
}

/// A wrapper note comes before the host text. Keep all other host details unchanged.
fn with_note(ev: *Eval, v: Value, note: []const u8) LuaFailure!Value {
    if (note.len == 0) return v;
    const field = if (v.kind == .table) get(ev, v.u.t, "text") else v;
    if (field.kind != .string) return v;
    const joined = try ev.arena.print("{s}\n{s}", .{ note, value.as_str(&ev.o, field) });
    if (v.kind != .table) return value.str_copy(&ev.o, ev.arena, joined);
    try put_text(ev, v.u.t, "text", joined);
    return v;
}

/// A helper's error names the line of its Lua call, as error(msg, 2) does. A coordination
/// helper's error has no position: the coordination answer is the whole text. transcript
/// checks its fields as the data helpers do.
fn at_caller(helper: Helper, from_lua: bool) bool {
    if (!from_lua) return false;
    return helper == .transcript or !is_coordination(helper);
}

/// A helper's error: at the line of the Lua call when `at_caller` says so, else without a
/// position.
fn fail_at(
    ev: *Eval,
    helper: Helper,
    from_lua: bool,
    comptime format: []const u8,
    args: anytype,
) LuaFailure {
    const problem = try ev.arena.print(format, args);
    // done{}'s field errors end with the whole form, as the reference's report_as gives them.
    const form: ?[]const u8 = switch (helper) {
        .done => DONE_FORM,
        .deliver => DELIVER_FORM,
        else => null,
    };
    const msg = if (form) |whole|
        try std.mem.concat(ev.arena, u8, &.{ problem, "\nform: ", whole })
    else
        problem;
    return if (at_caller(helper, from_lua)) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
}

const DONE_FORM = "done{status=\"pass\"|\"issues\"|\"blocked\", summary=\"...\", " ++
    "checks={{cmd=\"./test.sh\", exit=0}} or {{n=1, pass=true}}, issues={\"...\"}, " ++
    "not_checked={\"...\"}}";

const DELIVER_FORM = "deliver{verb=\"code\"|\"fix\"|\"investigate\"|\"design\"|\"docs\"|" ++
    "\"review\"|\"eval\", status=\"pass\"|\"issues\"|\"blocked\", summary=\"...\", " ++
    "checks={{cmd=\"./test.sh\", exit=0}}, result={...}}";

/// The compatibility calls have their own required fields and positional forms.
fn reference_coordination_fields(ev: *Eval, helper: Helper, given: Value) LuaFailure!Value {
    assert(helper == .decision);
    const by_id = is_table(ev, given) and get(ev, given.u.t, "id").kind != .nil;
    const form: NamedForm = if (by_id) .{
        .fields = &.{ "id", "result", "plan" },
        .field_text = "id, result, plan",
        .required = &.{ .{ .field = "id" }, .{ .field = "result" } },
        .custom_fields = true,
    } else .{
        .fields = &DECISION_FIELDS,
        .field_text = "what, why, evidence, result, step, plan",
        .required = &.{ .{ .field = "what" }, .{ .field = "why" }, .{ .field = "evidence" } },
        .custom_fields = true,
    };
    return value.table_value((try check_named_form(ev, helper, given, false, form)).table);
}

fn one_coordination_field(ev: *Eval, key: []const u8, field: Value) LuaFailure!Value {
    const table = try new_table(ev);
    try put(ev, table, key, field);
    return value.table_value(table);
}

pub fn subagent_wait_fields(ev: *Eval, given: Value, seconds: Value) LuaFailure!Value {
    if (!is_table(ev, given)) return eval.throw(ev, SUBAGENT_WAIT_USAGE);
    const named_ids = get(ev, given.u.t, "ids");
    const ids = either(named_ids, given);
    if (!is_table(ev, ids)) return eval.throw(ev, SUBAGENT_WAIT_USAGE);
    const fields = try new_table(ev);
    const list = try new_list(ev);
    const length: usize = @intCast(value.raw_len(&ev.o, ids.u.t));
    for (1..length + 1) |index| {
        const i: i64 = @intCast(index);
        try set_at(ev, list, i, at(ev, ids.u.t, i));
    }
    try put(ev, fields, "ids", value.table_value(list));
    if (value.truthy(named_ids)) {
        var input = given;
        const timeout = get(ev, given.u.t, "timeout");
        if (timeout.kind != .nil and get(ev, given.u.t, "seconds").kind == .nil) {
            const alias = try new_table(ev);
            var key = NIL;
            while (value.table_next(&ev.o, given.u.t, key)) |next| {
                if (next.k.kind == .nil) break;
                key = next.k;
                if (key.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, key), "timeout")) {
                    try put(ev, alias, "seconds", timeout);
                } else try value.raw_set(&ev.o, ev.arena, alias, key, next.v);
            }
            input = value.table_value(alias);
        }
        const named = try check_named(ev, .subagent_wait, input, false);
        const time = get(ev, named, "seconds");
        if (value.truthy(time)) try put(ev, fields, "seconds", time);
        const mail = get(ev, named, "mail");
        if (value.truthy(mail)) try put(ev, fields, "mail", mail);
    } else if (value.to_number(&ev.o, seconds)) |time| {
        try put(ev, fields, "seconds", time);
    }
    return value.table_value(fields);
}

/// The structured status/activity/brief table has no top-level null fields. A brief (or an
/// activity list) displays its text field; a single activity row has a line field instead.
pub fn status_look_result(ev: *Eval, details: Value) LuaFailure!Value {
    if (!is_table(ev, details)) return eval.throw(ev, try ev.arena.print(
        "bad argument #1 to 'for iterator' (table expected, got {s})",
        .{value.type_name(details)},
    ));
    const out = try new_table(ev);
    var key = NIL;
    while (value.table_next(&ev.o, details.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.v.kind == .table and next.v.u.t == ev.json_null) continue;
        try value.raw_set(&ev.o, ev.arena, out, next.k, next.v);
    }
    return if (get(ev, out, "text").kind == .string) text_result(ev, out) else value.table_value(out);
}

/// db{} and query{} rows hold no null fields: a SQL NULL reads as nil, not json.null, so
/// `row.x or default` works. Each row is replaced by a copy without them.
pub fn rows_without_null(ev: *Eval, details: TableId) LuaFailure!void {
    const rows = value.raw_get_str(&ev.o, details, "rows");
    if (!is_table(ev, rows)) return;
    const count = value.raw_len(&ev.o, rows.u.t);
    var index: i64 = 1;
    while (index <= count) : (index += 1) {
        const row = value.raw_get(&ev.o, rows.u.t, value.int_value(index));
        if (!is_table(ev, row)) continue;
        const out = try new_table(ev);
        var key = NIL;
        while (value.table_next(&ev.o, row.u.t, key)) |next| {
            if (next.k.kind == .nil) break;
            key = next.k;
            if (next.v.kind == .table and next.v.u.t == ev.json_null) continue;
            try value.raw_set(&ev.o, ev.arena, out, next.k, next.v);
        }
        const slot = value.int_value(index);
        try value.raw_set(&ev.o, ev.arena, rows.u.t, slot, value.table_value(out));
    }
}

/// The named argument table of a coordination helper, as it goes to the Coordination
/// interface: without the call options (expect, always), then through `check_named`. A value
/// that is no table, and claim's list of paths, go as they are.
pub fn coordination_fields(ev: *Eval, helper: Helper, given: Value) LuaFailure!Value {
    assert(is_coordination(helper));
    switch (helper) {
        .decision => return reference_coordination_fields(ev, helper, given),
        else => {},
    }
    if (helper == .db) switch (given.kind) {
        .nil => return eval.throw(ev, DB_NEEDS_SQL),
        .bool => return eval.throw(ev, if (value.truthy(given))
            "attempt to index a boolean value (local 'a')"
        else
            DB_NEEDS_SQL),
        .int, .float => return eval.throw(ev, "attempt to index a number value (local 'a')"),
        else => {},
    };
    if (!is_table(ev, given)) return given;
    if (helper == .claim and at(ev, given.u.t, 1).kind != .nil) return given;
    const copy = try new_table(ev);
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, given.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind == .string) {
            const key_text = value.as_str(&ev.o, next.k);
            if (tool_fields.parse_option(key_text)) |option| switch (option) {
                .always => continue,
                // Only string expect ("ok"|"fail"|"any") is a call outcome option; numeric
                // expect=N (e.g. subagent.cleanup{expect=N}) is a real argument.
                .expect => if (next.v.kind == .string) continue,
            };
        }
        try value.raw_set(&ev.o, ev.arena, copy, next.k, next.v);
    }
    if (helper == .db) try db_aliases(ev, copy);
    const input = value.table_value(copy);
    if (helper == .subagent_cancel) return value.table_value((try check_named_form(
        ev,
        helper,
        input,
        false,
        .{
            .fields = &.{ "id", "force", "reason" },
            .field_text = "id, force, reason",
            .required = &.{.{ .field = "id" }},
            .custom_fields = true,
        },
    )).table);
    if (helper == .wait and value.truthy(get(ev, copy, "ids"))) {
        if (!value.truthy(get(ev, copy, "mail")))
            return subagent_wait_fields(ev, input, NIL);
    }
    const named = try check_named(ev, helper, input, ev.builtin_lua);
    if (helper == .transcript) try transcript_args(ev, named);
    return value.table_value(named);
}

/// transcript's row count is `last or limit`: a number or a numeric string, else the arithmetic
/// error that `limit + 1` gives. A false field is no value.
fn transcript_args(ev: *Eval, t: TableId) LuaFailure!void {
    for ([_][]const u8{ "last", "limit", "from", "role", "tool", "grep" }) |key| {
        if (!value.truthy(get(ev, t, key))) try put(ev, t, key, NIL);
    }
    const key = if (get(ev, t, "last").kind == .nil) "limit" else "last";
    const given = get(ev, t, key);
    if (given.kind == .nil) return;
    const number = value.to_number(&ev.o, given) orelse return eval.throw(ev, try ev.arena.print(
        "attempt to perform arithmetic on a {s} value (local 'limit')",
        .{value.type_name(given)},
    ));
    try put(ev, t, key, if (number.kind == .float) num_value(number.u.f) else number);
}

const DB_NEEDS_SQL = "db: sql is required (one SELECT, or schema=true); " ++
    "fields: name, sql, args, limit, schema";

/// db{"SELECT ..."} gives sql; query= and q= are sql, db= is name, params= is args.
fn db_aliases(ev: *Eval, t: TableId) LuaFailure!void {
    if (at(ev, t, 1).kind != .nil and get(ev, t, "sql").kind == .nil) {
        try put(ev, t, "sql", at(ev, t, 1));
        try set_at(ev, t, 1, NIL);
    }
    const aliases = [_]struct { field: []const u8, names: []const []const u8 }{
        .{ .field = "sql", .names = &.{ "query", "q" } },
        .{ .field = "name", .names = &.{"db"} },
        .{ .field = "args", .names = &.{"params"} },
    };
    for (aliases) |alias| {
        for (alias.names) |name| {
            const given = get(ev, t, name);
            if (given.kind == .nil) continue;
            if (get(ev, t, alias.field).kind == .nil) try put(ev, t, alias.field, given);
            try put(ev, t, name, NIL);
        }
    }
}

/// One call of a native helper.
const Call = struct {
    ev: *Eval,
    context: *Context,
    helper: Helper,
    /// Lua code called the helper: an error of a helper that `at_caller` names gives the line
    /// of that call, as error(msg, 2) does. Called by pcall or another built-in, no position.
    from_lua: bool,

    fn of(ev: *Eval, f: FuncId) Call {
        const index = @backingInt(f);
        const state = ev.o.natives.items(.state)[ev.o.native_index(index)].?;
        const tag: i64 = ev.o.natives.items(.vals)[ev.o.native_index(index)][0].u.i;
        return .{
            .ev = ev,
            .context = @ptrCast(@alignCast(state)),
            .helper = @fromBackingInt(@as(@typeInfo(Helper).@"enum".tag_type, @intCast(tag))),
            .from_lua = ev.builtin_lua,
        };
    }

    fn name(c: Call) []const u8 {
        return @tagName(c.helper);
    }

    fn fail(c: Call, msg: []const u8) LuaFailure {
        if (at_caller(c.helper, c.from_lua)) return eval.throw_at_caller(c.ev, msg);
        return eval.throw(c.ev, msg);
    }

    fn failf(c: Call, comptime format: []const u8, args: anytype) LuaFailure {
        return c.fail(try c.ev.arena.print(format, args));
    }

    /// A catalog tool of that name.
    fn has_tool(c: Call, tool_name: []const u8) bool {
        for (c.context.catalog) |t| {
            if (std.mem.eql(u8, t.name, tool_name)) return true;
        }
        return false;
    }

    /// The catalog tool of a check helper (check, tests, gate, headless), or the error that this
    /// server has none. tools.NAME of a helper is the helper itself, so only the catalog counts.
    fn tool_for(c: Call) LuaFailure!void {
        if (!c.has_tool(c.name())) return c.failf(
            "{s}: not available in this server yet (no {s} tool)",
            .{ c.name(), c.name() },
        );
    }

    /// tools.NAME(args) or, structured, tools.NAME(args, {structured=true, expect="any"}): the
    /// first value.
    fn call_tool(c: Call, tool_name: []const u8, args: Value, structured: bool) LuaFailure!Value {
        return c.call_tool_with(tool_name, args, if (structured) .structured else .plain);
    }

    const ToolMode = enum { plain, structured, test_runner, git_query, refs_scan };

    fn call_tool_with(c: Call, tool_name: []const u8, args: Value, mode: ToolMode) LuaFailure!Value {
        const ev = c.ev;
        const f = get(ev, c.context.tools, tool_name);
        if (f.kind == .nil) return c.failf(
            "{s}: not available in this server yet (no {s} tool)",
            .{ c.name(), tool_name },
        );
        var argv: [2]Value = .{ args, NIL };
        var count: usize = 1;
        if (mode != .plain) {
            const options = try new_table(ev);
            try put(ev, options, "structured", value.TRUE);
            try put_text(ev, options, "expect", "any");
            argv[1] = value.table_value(options);
            count = 2;
        }
        const r = switch (mode) {
            .plain => try eval.call_value(ev, f, argv[0..count]),
            .structured => try c.context.helper_bash(ev, f, &argv, .tool),
            .test_runner => try c.context.helper_bash(ev, f, &argv, .test_runner),
            .git_query => try c.context.helper_bash(ev, f, &argv, .git_query),
            .refs_scan => try c.context.helper_bash(ev, f, &argv, .refs_scan),
        };
        return if (r.len > 0) r[0] else NIL;
    }

    /// The Coordination call of this helper with the argument table `args`: its result; its
    /// failure raises.
    fn coordinate(c: Call, args: TableId) LuaFailure!catalog_module.Result {
        const link = c.context.coordination orelse return c.failf(
            "{s}: not available in this server yet",
            .{c.name()},
        );
        const args_json = try c.ev.arena.dupe(
            u8,
            try json.encode(c.ev, &.{value.table_value(args)}),
        );
        const r = try link.call(
            link.context,
            c.ev.arena,
            c.helper,
            args_json,
            c.context.stop,
            null,
        );
        if (r.failed) return c.fail(r.text);
        return r;
    }

    /// A Coordination result as the script gets it: its details as a text result, or their
    /// field `key`; its text when it has no details.
    fn answer(c: Call, r: catalog_module.Result, key: ?[]const u8) LuaFailure!Value {
        const ev = c.ev;
        if (r.details_json.len == 0) return value.str_copy(&ev.o, ev.arena, r.text);
        const details = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, r.details_json));
        if (!is_table(ev, details)) return details;
        if (key) |k| return get(ev, details.u.t, k);
        return text_result(ev, details.u.t);
    }

    /// The table of named arguments: every key is a field of the helper (or expect), as
    /// `check_named` checks it.
    fn named(c: Call, t: Value) LuaFailure!TableId {
        return check_named(c.ev, c.helper, t, c.from_lua);
    }

    /// `named`, with the note of the typos it took.
    fn named_noted(c: Call, t: Value) LuaFailure!NamedFields {
        return check_named_noted(c.ev, c.helper, t, c.from_lua);
    }

    fn required(c: Call, t: TableId, field: []const u8) LuaFailure!Value {
        const v = get(c.ev, t, field);
        if (v.kind == .nil) return c.failf(
            "{s}: {s} is required; fields: {s}",
            .{ c.name(), field, FIELD_TEXT.get(c.helper) },
        );
        return v;
    }

    /// The path of a file helper's call; an error names the helper.
    fn path_of(c: Call, path_value: Value) LuaFailure![]const u8 {
        const ev = c.ev;
        if (path_value.kind != .string or path_value.n == 0) return switch (c.helper) {
            .lines, .jsonl => c.failf("{s}: a path string is required", .{c.name()}),
            else => c.failf(
                "{s}({s}): a path string is required",
                .{ c.name(), path_shown(ev, path_value) },
            ),
        };
        const path = try ev.arena.dupe(u8, value.as_str(&ev.o, path_value));
        if (c.helper != .jsonl and std.mem.startsWith(u8, path, "[exit ")) {
            return c.fail(try exit_line_text(ev.arena, path));
        }
        return path;
    }

    /// A cursor over the pages of a file, at its first page; an error names the helper and the
    /// path.
    fn cursor(c: Call, path_value: Value) LuaFailure!TableId {
        const ev = c.ev;
        const path = try c.path_of(path_value);
        const page = try c.context.read_page(ev, path, 1, 0);
        if (page.binary) return c.failf("{s}({s}): is a binary file", .{ c.name(), path });
        if (page.err.len > 0) return c.failf("{s}({s}): {s}", .{ c.name(), path, page.err });
        const t = try new_table(ev);
        try put_text(ev, t, "path", path);
        try put_page(ev, t, page);
        try put(ev, t, "n", value.int_value(0));
        return t;
    }
};

// ---- value access. A string's bytes live until the next append to the byte store (each new
// string and each new string key): the helpers copy a text they keep past such an append.

fn get(ev: *Eval, t: TableId, key: []const u8) Value {
    return value.raw_get_str(&ev.o, t, key);
}

fn put(ev: *Eval, t: TableId, key: []const u8, v: Value) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, t, key, v);
}

fn put_text(ev: *Eval, t: TableId, key: []const u8, text: []const u8) LuaFailure!void {
    const v = try value.str_copy(&ev.o, ev.arena, text);
    try value.raw_set_str(&ev.o, ev.arena, t, key, v);
}

fn at(ev: *Eval, t: TableId, i: i64) Value {
    return value.raw_get(&ev.o, t, value.int_value(i));
}

fn set_at(ev: *Eval, t: TableId, i: i64, v: Value) LuaFailure!void {
    try value.raw_set(&ev.o, ev.arena, t, value.int_value(i), v);
}

fn new_table(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .none);
}

/// A list that json.encode writes as an array, also when it is empty.
fn new_list(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .array);
}

/// A result whose tostring, and whose value as the script's result, is its `text` field; its
/// methods are the string functions, so r:match(p) reads the text.
pub fn text_result(ev: *Eval, t: TableId) Value {
    ev.o.tables.items(.meta)[@backingInt(t)] = .text;
    ev.o.tables.items(.mt)[@backingInt(t)] = ev.string_mt;
    return value.table_value(t);
}

fn is_table(ev: *const Eval, v: Value) bool {
    return v.kind == .table and v.u.t != ev.json_null;
}

fn either(a: Value, b: Value) Value {
    return if (value.truthy(a)) a else b;
}

/// t[key] with metatables: a structured result's outcome fields are read so.
fn get_field(ev: *Eval, t: Value, key: []const u8) LuaFailure!Value {
    if (t.kind != .table) return NIL;
    return eval.index_value(ev, t, try value.str_copy(&ev.o, ev.arena, key), null);
}

/// tostring(v), in the arena.
fn tostring(ev: *Eval, v: Value) LuaFailure![]const u8 {
    const s = try meta.tostring_meta(ev, v);
    return ev.arena.dupe(u8, value.as_str(&ev.o, s));
}

/// A value as pick and the errors show it: nil, null, JSON of a table, else tostring.
fn shown(ev: *Eval, v: Value) LuaFailure![]const u8 {
    if (v.kind == .nil) return "nil";
    if (v.kind == .table and v.u.t == ev.json_null) return "null";
    if (v.kind == .table) return ev.arena.dupe(u8, try json.encode(ev, &.{v}));
    return tostring(ev, v);
}

/// A string value's bytes, in the arena; "" for another value.
fn text_of(ev: *Eval, v: Value) Allocator.Error![]const u8 {
    if (v.kind != .string) return "";
    return ev.arena.dupe(u8, value.as_str(&ev.o, v));
}

/// s as one shell word.
fn quote(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, ch);
    }
    try out.append(arena, '\'');
    return out.items;
}

/// The lines of a text: a line end is \n or \r\n; a last line end starts no line.
const LineIter = struct {
    s: []const u8,
    pos: usize = 0,
    n: i64 = 0,

    const Range = struct { start: usize, end: usize };

    fn next_range(it: *LineIter) ?Range {
        if (it.pos >= it.s.len) return null;
        const start = it.pos;
        var end = it.s.len;
        if (std.mem.findScalar(u8, it.s[start..], '\n')) |e| {
            end = start + e;
            it.pos = end + 1;
        } else {
            it.pos = it.s.len;
        }
        if (end > start and it.s[end - 1] == '\r') end -= 1;
        it.n += 1;
        return .{ .start = start, .end = end };
    }

    fn next(it: *LineIter) ?[]const u8 {
        const r = it.next_range() orelse return null;
        return it.s[r.start..r.end];
    }
};

/// The last n lines of a text, joined by \n.
fn last_lines(arena: Allocator, s: []const u8, n: usize) Allocator.Error![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    var it: LineIter = .{ .s = s };
    while (it.next()) |line| try all.append(arena, line);
    const from = all.items.len -| n;
    return std.mem.join(arena, "\n", all.items[from..]);
}

fn all_digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn has_text(s: []const u8) bool {
    for (s) |ch| {
        if (!std.ascii.isWhitespace(ch)) return true;
    }
    return false;
}

// ---- data

/// pick(r, fields, max): the named fields of each item of a result, a list or one record.
fn lua_pick(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const keep_usage = PICK_USAGE ++ "; give the fields to keep";
    const r = lib.arg(args, 0);
    if (r.kind != .table) return eval.throw(ev, PICK_USAGE);
    var fields: std.ArrayList([]const u8) = .empty;
    const given = lib.arg(args, 1);
    if (given.kind == .string) {
        try fields.append(ev.arena, try text_of(ev, given));
    } else {
        if (!is_table(ev, given) or at(ev, given.u.t, 1).kind == .nil) return eval.throw(
            ev,
            keep_usage,
        );
        const count = value.raw_len(&ev.o, given.u.t);
        var i: i64 = 1;
        while (i <= count) : (i += 1) {
            const field = at(ev, given.u.t, i);
            if (field.kind == .nil) break;
            if (field.kind != .string) return eval.throw(ev, keep_usage);
            try fields.append(ev.arena, try text_of(ev, field));
        }
    }
    var max: i64 = PICK_MAX;
    const max_value = lib.arg(args, 2);
    if (max_value.kind != .nil) {
        if (max_value.kind != .int or max_value.u.i < 1) return eval.throw(
            ev,
            "pick: max is an integer from 1",
        );
        max = max_value.u.i;
    }
    const items_value = get(ev, r.u.t, "items");
    const result = items_value.kind == .table;
    var all = r.u.t;
    var single = false;
    if (result) {
        all = items_value.u.t;
    } else {
        const first = value.table_next(&ev.o, r.u.t, NIL);
        const empty = first == null or first.?.k.kind == .nil;
        single = !empty and at(ev, r.u.t, 1).kind == .nil;
    }
    const n: i64 = if (single) 1 else value.raw_len(&ev.o, all);
    const items = try new_list(ev);
    var lines: std.ArrayList(u8) = .empty;
    const shown_count = @min(n, max);
    var i: i64 = 1;
    while (i <= shown_count) : (i += 1) {
        const item = if (single) r else at(ev, all, i);
        if (!is_table(ev, item)) return eval.throw(
            ev,
            try ev.arena.print("{s}; item {d} is a {s}", .{ PICK_USAGE, i, type_word(ev, item) }),
        );
        const kept = try new_table(ev);
        const path = get(ev, item.u.t, "path");
        const line = get(ev, item.u.t, "line");
        try put(ev, kept, "path", path);
        try put(ev, kept, "line", line);
        if (i > 1) try lines.append(ev.arena, '\n');
        var parts: u32 = 0;
        if (path.kind != .nil and line.kind != .nil) {
            try lines.print(
                ev.arena,
                "{s}:{s}",
                .{ try tostring(ev, path), try tostring(ev, line) },
            );
            parts = 1;
        } else if (path.kind != .nil or line.kind != .nil) {
            try lines.appendSlice(
                ev.arena,
                try tostring(ev, if (path.kind != .nil) path else line),
            );
            parts = 1;
        }
        for (fields.items) |field| {
            if (std.mem.eql(u8, field, "path") or std.mem.eql(u8, field, "line")) continue;
            const v = get(ev, item.u.t, field);
            try put(ev, kept, field, v);
            if (parts > 0) try lines.append(ev.arena, ' ');
            parts += 1;
            try lines.print(ev.arena, "{s}={s}", .{ field, try shown(ev, v) });
        }
        try set_at(ev, items, i, value.table_value(kept));
    }
    if (shown_count > 0) try pick_known(
        ev,
        if (single) r.u.t else all,
        single,
        shown_count,
        fields.items,
    );
    var source_cut = false;
    if (result) {
        const more = get(ev, r.u.t, "more");
        const truncated = get(ev, r.u.t, "truncated");
        const partial = get(ev, r.u.t, "partial");
        source_cut =
            (truncated.kind == .bool and truncated.u.b) or
            (partial.kind == .bool and partial.u.b) or value.truthy(more);
    }
    if (n > max) {
        if (lines.items.len > 0) try lines.append(ev.arena, '\n');
        try lines.print(ev.arena, "[{d} more: max={d}]", .{ n - max, max });
    }
    const out = try new_table(ev);
    try put(ev, out, "items", value.table_value(items));
    try put(ev, out, "shown", value.int_value(@max(shown_count, 0)));
    try put_text(ev, out, "text", lines.items);
    try put(ev, out, "truncated", bool_value(source_cut or n > max));
    const total = if (result) get(ev, r.u.t, "total") else NIL;
    if (total.kind == .int or total.kind == .float) {
        try put(ev, out, "total", total);
    } else if (!source_cut) {
        try put(ev, out, "total", value.int_value(n));
    }
    if (result) {
        const path = get(ev, r.u.t, "path");
        if (path.kind == .string) try put(ev, out, "path", path);
    }
    return lib.ret1(ev, text_result(ev, out));
}

/// The fields pick keeps for every result kind, also when no item has them.
const PICK_KNOWN = [_][]const u8{
    "after",
    "before",
    "col",
    "def",
    "depth",
    "kind",
    "label",
    "last",
    "line",
    "parent",
    "path",
    "signature",
    "source",
    "symbol",
    "symbol_kind",
    "text",
};

/// "a number", "a string", "a boolean", "a function": the type of a value as an error names it.
fn type_word(ev: *const Eval, v: Value) []const u8 {
    if (v.kind == .table and v.u.t == ev.json_null) return "null";
    return value.type_name(v);
}

/// The keys of a pick item as text: 1..#t of a list, else its keys.
fn item_keys(ev: *Eval, t: TableId, keys: *std.ArrayList([]const u8)) LuaFailure!void {
    const n = value.raw_len(&ev.o, t);
    if (n > 0) {
        var i: i64 = 1;
        while (i <= n) : (i += 1) try keys.append(ev.arena, try ev.arena.print("{d}", .{i}));
        return;
    }
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        try keys.append(ev.arena, try tostring(ev, next.k));
    }
}

/// A field that no shown item has and no result kind keeps is an error that lists the fields
/// the items have.
fn pick_known(
    ev: *Eval,
    all: TableId,
    single: bool,
    count: i64,
    fields: []const []const u8,
) LuaFailure!void {
    var keys: std.ArrayList([]const u8) = .empty;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const item = if (single) value.table_value(all) else at(ev, all, i);
        try item_keys(ev, item.u.t, &keys);
    }
    var missing: std.ArrayList([]const u8) = .empty;
    for (fields) |field| {
        if (contains(&PICK_KNOWN, field) or contains(keys.items, field)) continue;
        if (!contains(missing.items, field)) try missing.append(ev.arena, field);
    }
    if (missing.items.len == 0) return;
    var names: std.ArrayList([]const u8) = .empty;
    for (keys.items) |k| {
        if (!contains(names.items, k)) try names.append(ev.arena, k);
    }
    for (PICK_KNOWN) |k| {
        if (!contains(names.items, k)) try names.append(ev.arena, k);
    }
    std.mem.sort([]const u8, names.items, {}, text_less);
    return eval.throw(
        ev,
        try ev.arena.print(
            "pick: unknown field {s}; fields: {s}",
            .{
                try std.mem.join(ev.arena, ", ", missing.items),
                try std.mem.join(ev.arena, ", ", names.items),
            },
        ),
    );
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, s)) return true;
    }
    return false;
}

// ---- the cursor of lines and jsonl: a table of the page's text ("content"), the position in it
// ("pos"), the count of lines given ("n"), the path ("path", nil for a text) and the next page's
// first line and byte ("next", "next_byte"; next 0: no next page). A page holds whole lines, so
// the pages read in turn give the lines of the whole file, whatever its size.

/// Puts a page into a cursor, at its start.
fn put_page(ev: *Eval, t: TableId, page: Page) LuaFailure!void {
    try put_text(ev, t, "content", page.content);
    try put(ev, t, "pos", value.int_value(0));
    try put(ev, t, "next", value.int_value(page.next));
    try put(ev, t, "next_byte", value.int_value(page.next_byte));
}

/// The next line of a cursor, null at the end of the file. A page that ends reads the next one;
/// a page that cannot be read raises "NAME(PATH) line N: ...", N the line it would give.
fn cursor_next(
    ev: *Eval,
    context: *Context,
    t: TableId,
    name: []const u8,
    from_lua: bool,
) LuaFailure!?Value {
    // A page with bytes gives a line: at most the current page and one more.
    for (0..2) |_| {
        const content = get(ev, t, "content");
        var it: LineIter = .{
            .s = value.as_str(&ev.o, content),
            .pos = @intCast(get(ev, t, "pos").u.i),
            .n = get(ev, t, "n").u.i,
        };
        if (it.next_range()) |r| {
            // A part of a string in the store is not copied.
            const line = try value.str_copy(
                &ev.o,
                ev.arena,
                value.as_str(&ev.o, content)[r.start..r.end],
            );
            try put(ev, t, "pos", value.int_value(@intCast(it.pos)));
            try put(ev, t, "n", value.int_value(it.n));
            return line;
        }
        const next = get(ev, t, "next").u.i;
        if (next <= 0) return null;
        const path = try text_of(ev, get(ev, t, "path"));
        const page = try context.read_page(ev, path, next, get(ev, t, "next_byte").u.i);
        if (page.binary or page.err.len > 0) {
            const why = if (page.binary) "is a binary file" else page.err;
            const msg = try ev.arena.print(
                "{s}({s}) line {d}: {s}",
                .{ name, path, it.n + 1, why },
            );
            return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
        }
        // An empty page ends the file: no read repeats.
        if (page.content.len == 0) return null;
        try put_page(ev, t, page);
    }
    return null;
}

/// A cursor over a text that holds a newline: one page, no next.
fn text_cursor(ev: *Eval, text: Value) LuaFailure!TableId {
    const t = try new_table(ev);
    try put(ev, t, "content", text);
    try put(ev, t, "pos", value.int_value(0));
    try put(ev, t, "n", value.int_value(0));
    try put(ev, t, "next", value.int_value(0));
    return t;
}

/// The context of a built-in that a helper made (its state).
fn context_of(ev: *Eval, f: FuncId) *Context {
    return @ptrCast(@alignCast(ev.o.natives.items(.state)[ev.o.native_index(@backingInt(f))].?));
}

/// lines(path or text): an iterator of (line, n). A path is read page by page.
fn lua_lines(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const x = lib.arg(args, 0);
    const is_text = x.kind == .string and std.mem.findScalar(
        u8,
        value.as_str(&ev.o, x),
        '\n',
    ) != null;
    const t = if (is_text) try text_cursor(ev, x) else try c.cursor(x);
    const it = try lib.builtin(ev, "lines", lua_line_next);
    const vals = try ev.arena.alloc(Value, 1);
    vals[0] = value.table_value(t);
    ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(it.u.func))] = vals;
    ev.o.natives.items(.state)[ev.o.native_index(@backingInt(it.u.func))] = c.context;
    return lib.ret1(ev, it);
}

/// The next (line, n) of a lines iterator: its cursor is its value.
fn lua_line_next(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = args;
    const t = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))][0].u.t;
    const line = try cursor_next(
        ev,
        context_of(ev, f),
        t,
        "lines",
        ev.builtin_lua,
    ) orelse return lib.ret1(ev, NIL);
    return lib.ret2(ev, line, get(ev, t, "n"));
}

/// jsonl(path): a table of the JSON values of the lines that are not blank, read page by page.
/// A call gives the next value; t[i] reads up to the i-th. The metatable is the cursor and holds
/// the count read.
fn lua_jsonl(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const mt = try c.cursor(lib.arg(args, 0));
    const values = try new_table(ev);
    const call = try lib.builtin(ev, "jsonl", jsonl_call);
    const index = try lib.builtin(ev, "jsonl", jsonl_index);
    ev.o.natives.items(.state)[ev.o.native_index(@backingInt(call.u.func))] = c.context;
    ev.o.natives.items(.state)[ev.o.native_index(@backingInt(index.u.func))] = c.context;
    try put(ev, mt, "__call", call);
    try put(ev, mt, "__index", index);
    try put(ev, mt, "count", value.int_value(0));
    ev.o.tables.items(.mt)[@backingInt(values)] = mt;
    return lib.ret1(ev, value.table_value(values));
}

/// The next JSON value of a jsonl table, nil past the last line.
fn jsonl_pull(ev: *Eval, context: *Context, mt: TableId, from_lua: bool) LuaFailure!Value {
    // The lines of the file bound the loop.
    while (try cursor_next(ev, context, mt, "jsonl", from_lua)) |line| {
        if (!has_text(value.as_str(&ev.o, line))) continue;
        switch (try json.decode_text(ev, line, line.n)) {
            .ok => |v| return v,
            .err => {
                const path = try text_of(ev, get(ev, mt, "path"));
                const msg = try ev.arena.print(
                    "jsonl({s}) line {d}: JSON decode failed",
                    .{ path, get(ev, mt, "n").u.i },
                );
                return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
            },
        }
    }
    return NIL;
}

/// Keeps v as the next value of the jsonl table t.
fn jsonl_keep(ev: *Eval, t: TableId, mt: TableId, v: Value) LuaFailure!void {
    const count = get(ev, mt, "count").u.i + 1;
    try put(ev, mt, "count", value.int_value(count));
    try set_at(ev, t, count, v);
}

fn jsonl_call(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const from_lua = ev.builtin_lua;
    const t = lib.arg(args, 0);
    assert(t.kind == .table);
    const mt = meta.table_mt(ev, t.u.t);
    const v = try jsonl_pull(ev, context_of(ev, f), mt, from_lua);
    if (v.kind != .nil) try jsonl_keep(ev, t.u.t, mt, v);
    return lib.ret1(ev, v);
}

fn jsonl_index(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const from_lua = ev.builtin_lua;
    const t = lib.arg(args, 0);
    const k = lib.arg(args, 1);
    assert(t.kind == .table);
    if (k.kind != .int) return lib.ret1(ev, NIL);
    const mt = meta.table_mt(ev, t.u.t);
    // Each pull reads a line or ends: the lines of the text bound the loop.
    while (get(ev, mt, "count").u.i < k.u.i) {
        const v = try jsonl_pull(ev, context_of(ev, f), mt, from_lua);
        if (v.kind == .nil) return lib.ret1(ev, NIL);
        try jsonl_keep(ev, t.u.t, mt, v);
    }
    return lib.ret1(ev, value.raw_get(&ev.o, t.u.t, k));
}

/// The first and last line of one read_lines item: N, "N" or "A-B".
fn range_of(ev: *Eval, item: Value) ?[2]i64 {
    if (item.kind == .int) return .{ item.u.i, item.u.i };
    if (item.kind != .string) return null;
    const s = std.mem.trim(u8, value.as_str(&ev.o, item), &std.ascii.whitespace);
    if (all_digits(s)) {
        const n = std.fmt.parseInt(i64, s, 10) catch return null;
        return .{ n, n };
    }
    const dash = std.mem.findScalar(u8, s, '-') orelse return null;
    const a = std.mem.trim(u8, s[0..dash], &std.ascii.whitespace);
    const b = std.mem.trim(u8, s[dash + 1 ..], &std.ascii.whitespace);
    if (!all_digits(a) or !all_digits(b)) return null;
    return .{
        std.fmt.parseInt(i64, a, 10) catch return null,
        std.fmt.parseInt(i64, b, 10) catch return null,
    };
}

fn first_less(_: void, x: [2]i64, y: [2]i64) bool {
    return x[0] < y[0];
}

/// read_lines{path, lines}: {path, items={{line, text}}, total, missing, text}; the text has
/// the numbered lines, then the asked lines past the end.
fn lua_read_lines(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try c.named(lib.arg(args, 0));
    const path = get(ev, t, "path");
    if (path.kind != .string or path.n == 0) return c.fail(
        comptime SPECS.get(.read_lines).usage ++ ": path is a file",
    );
    const want = try c.required(t, "lines");
    var ranges: std.ArrayList([2]i64) = .empty;
    if (want.kind == .table) {
        const count = value.raw_len(&ev.o, want.u.t);
        var i: i64 = 1;
        while (i <= count) : (i += 1) {
            const item = at(ev, want.u.t, i);
            if (item.kind == .nil) break;
            try ranges.append(ev.arena, try read_range(c, item));
        }
    } else {
        try ranges.append(ev.arena, try read_range(c, want));
    }
    std.mem.sort([2]i64, ranges.items, {}, first_less);
    var count: i64 = 0;
    var last: i64 = 0;
    for (ranges.items) |r| {
        if (r[1] <= last) continue;
        const first = @max(r[0], last + 1);
        const length = r[1] - first + 1;
        if (length > READ_LINES_MAX - count) return c.failf(
            "read_lines: more than {d} lines; ask for fewer",
            .{READ_LINES_MAX},
        );
        count += length;
        last = r[1];
    }
    const items = try new_list(ev);
    const missing = try new_list(ev);
    var out: std.ArrayList(u8) = .empty;
    var past: std.ArrayList(u8) = .empty;
    var total = NIL;
    last = 0;
    for (ranges.items) |r| {
        if (r[1] <= last) continue;
        const first = @max(r[0], last + 1);
        const page = try line_span_page(c, path, first, r[1]);
        if (page.total.kind != .nil) total = page.total;
        var it: LineIter = .{ .s = page.content };
        var n = first;
        while (true) {
            if (it.next()) |line| {
                if (out.items.len > 0) try out.append(ev.arena, '\n');
                try out.print(ev.arena, "{d:>6}\t{s}", .{ @as(u64, @intCast(n)), line });
                const item = try new_table(ev);
                try put(ev, item, "line", value.int_value(n));
                try put_text(ev, item, "text", line);
                try set_at(ev, items, @intCast(value.raw_len(&ev.o, items) + 1), value.table_value(item));
            } else {
                if (past.items.len > 0) try past.appendSlice(ev.arena, ", ");
                try past.print(ev.arena, "{d}", .{n});
                try set_at(ev, missing, @intCast(value.raw_len(&ev.o, missing) + 1), value.int_value(n));
            }
            if (n == r[1]) break;
            n += 1;
        }
        last = r[1];
    }
    if (past.items.len > 0) {
        if (out.items.len > 0) try out.append(ev.arena, '\n');
        try out.appendSlice(ev.arena, "[past the end");
        if (total.kind == .int) try out.print(ev.arena, " ({d} lines)", .{total.u.i});
        try out.print(ev.arena, ": {s}]", .{past.items});
    }
    const result = try new_table(ev);
    try put(ev, result, "path", path);
    try put(ev, result, "items", value.table_value(items));
    try put(ev, result, "total", total);
    try put(ev, result, "missing", value.table_value(missing));
    try put_text(ev, result, "text", out.items);
    return lib.ret1(ev, text_result(ev, result));
}

const SpanPage = struct { content: []const u8, total: Value };

// reference: src/cm_lib/tools.odin:1080
fn line_span_page(c: Call, path: Value, first: i64, last: i64) LuaFailure!SpanPage {
    const ev = c.ev;
    const fields = try new_table(ev);
    try put(ev, fields, "path", path);
    try put(ev, fields, "offset", value.int_value(first));
    try put(ev, fields, "limit", value.int_value(last - first + 1));
    try put(ev, fields, "raw", value.TRUE);
    const page = try c.call_tool("read", value.table_value(fields), true);
    if (!value.truthy(try get_field(ev, page, "ok"))) {
        const failure = try text_of(ev, try get_field(ev, page, "text"));
        return c.context.tool_error(ev, .read, failure);
    }
    const content = try get_field(ev, page, "content");
    if (content.kind != .string) return c.fail("read_lines: read gave no exact content");
    const next = try get_field(ev, page, "next");
    const end = try get_field(ev, page, "last");
    if (next.kind == .int and end.kind == .int and end.u.i < last) return c.failf(
        "read_lines: incomplete page; ask for fewer lines near {d}",
        .{next.u.i},
    );
    var total = try get_field(ev, page, "total");
    if (total.kind == .nil and next.kind == .nil and end.kind == .int and end.u.i >= first) {
        total = end;
    }
    return .{ .content = try text_of(ev, content), .total = total };
}

fn read_range(c: Call, item: Value) LuaFailure![2]i64 {
    const r = range_of(c.ev, item) orelse return no_range(c, item);
    if (r[0] < 1 or r[1] < r[0]) return no_range(c, item);
    return r;
}

fn no_range(c: Call, item: Value) LuaFailure {
    return c.failf(
        "read_lines: {s} is no line or range; lines={{12, \"40-45\"}}",
        .{try shown(c.ev, item)},
    );
}

const Window = struct { first: Value, last: Value };
const WindowOp = enum { add, subtract };

fn window_op(a: Value, b: Value, op: WindowOp) Value {
    if (a.kind == .int and b.kind == .int) return value.int_value(switch (op) {
        .add => a.u.i +% b.u.i,
        .subtract => a.u.i -% b.u.i,
    });
    const x = value.to_float(a);
    const y = value.to_float(b);
    return value.float_value(switch (op) {
        .add => x + y,
        .subtract => x - y,
    });
}

fn window_count(ev: *Eval, v: Value, comptime before: bool) LuaFailure!Value {
    if (value.to_number(&ev.o, v)) |n| return n;
    const op = if (before) "sub" else "add";
    const name = if (before) "before" else "after";
    const msg = if (v.kind == .string)
        "attempt to " ++ op ++ " a 'number' with a 'string'"
    else
        try ev.arena.print("attempt to perform arithmetic on a {s} value (local '" ++ name ++
            "')", .{value.type_name(v)});
    // This arithmetic fails inside the helper, not at the script's call site.
    const AROUND_ARITHMETIC_LINE = 891;
    return eval.throw(ev, try ev.arena.print(
        "[string \"ymir-prelude\"]:{d}: {s}",
        .{ AROUND_ARITHMETIC_LINE, msg },
    ));
}

/// Grep one file without expansion. Only a numeric prefix before the first colon names a hit.
fn lua_around(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = lib.arg(args, 0);
    const usage = SPECS.get(.around).usage;
    if (!is_table(ev, given)) return c.fail(usage);
    const path = get(ev, given.u.t, "path");
    const pattern = get(ev, given.u.t, "pattern");
    if (path.kind != .string or pattern.kind != .string) return c.fail(usage);
    const t = try c.named(given);
    const one = value.int_value(1);
    const before = either(get(ev, t, "before"), value.int_value(3));
    const after = either(get(ev, t, "after"), value.int_value(12));
    const grep_args = try new_table(ev);
    try put_text(ev, grep_args, "expand", "none");
    try put(ev, grep_args, "limit", either(get(ev, t, "max"), value.int_value(20)));
    // Keep the legacy request field so field validation reports its removal.
    try put(ev, grep_args, "list", value.TRUE);
    try put(ev, grep_args, "path", path);
    try put(ev, grep_args, "pattern", pattern);
    const found = try c.call_tool("grep", value.table_value(grep_args), false);
    var lines = std.mem.splitScalar(u8, try tostring(ev, found), '\n');
    var windows: std.ArrayList(Window) = .empty;
    while (lines.next()) |line| {
        const prefix, _ = std.mem.cutScalar(u8, line, ':') orelse continue;
        const n = value.str_to_number(prefix) orelse continue;
        const start = window_op(n, try window_count(ev, before, true), .subtract);
        const first = if (value.lt_num(one, start)) start else one;
        const last = window_op(n, try window_count(ev, after, false), .add);
        if (windows.items.len > 0) {
            const w = &windows.items[windows.items.len - 1];
            if (!value.lt_num(window_op(w.last, one, .add), first)) {
                if (value.lt_num(w.last, last)) w.last = last;
                continue;
            }
        }
        try windows.append(ev.arena, .{ .first = first, .last = last });
    }
    if (windows.items.len == 0) return lib.ret1(ev, found);
    var out: std.ArrayList(u8) = .empty;
    for (windows.items, 0..) |w, i| {
        const read_args = try new_table(ev);
        try put(
            ev,
            read_args,
            "limit",
            window_op(window_op(w.last, w.first, .subtract), one, .add),
        );
        try put(ev, read_args, "offset", w.first);
        try put(ev, read_args, "path", path);
        const part = try tostring(ev, try c.call_tool("read", value.table_value(read_args), false));
        if (i > 0) try out.appendSlice(ev.arena, "\n…\n");
        try out.appendSlice(ev.arena, part);
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, out.items));
}

// ---- code structure: region, outline, refs and where call the read and grep definition forms.

/// The named arguments of a code structure helper; a value that is no table raises its usage.
fn structure_args(c: Call, given: Value) LuaFailure!TableId {
    if (!is_table(c.ev, given)) return c.fail(SPECS.get(c.helper).usage);
    return c.named(given);
}

/// A string field: its value, or the usage error when it is no string or empty.
fn text_field(c: Call, t: TableId, field: []const u8) LuaFailure!Value {
    const v = try c.required(t, field);
    if (v.kind != .string or v.n == 0) return c.failf(
        "{s}: {s} is a string; {s}",
        .{ c.name(), field, SPECS.get(c.helper).usage },
    );
    return v;
}

/// The read tool owns the text, including its rendering of a filtered outline.
fn lua_outline(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = try wrapped(ev, lib.arg(args, 0), "path", null);
    const t = try structure_args(c, given);
    const path = get(ev, t, "path");
    if (path.kind != .string) return c.fail(SPECS.get(.outline).usage);
    const request = try new_table(ev);
    try put(ev, request, "kinds", get(ev, t, "kinds"));
    try put(ev, request, "outline", value.TRUE);
    try put(ev, request, "path", path);
    const r = try c.call_tool("read", value.table_value(request), false);
    return lib.ret1(ev, try meta.tostring_meta(ev, r));
}

fn lua_region(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try structure_args(c, lib.arg(args, 0));
    const path = get(ev, t, "path");
    const line = get(ev, t, "line");
    const n = if (line.kind == .nil) get(ev, t, "region") else line;
    if (path.kind != .string or (n.kind != .int and n.kind != .float)) {
        return c.fail(SPECS.get(.region).usage);
    }
    const request = try new_table(ev);
    try put(ev, request, "path", path);
    try put(ev, request, "region", n);
    const r = try c.call_tool("read", value.table_value(request), false);
    return lib.ret1(ev, try meta.tostring_meta(ev, r));
}

/// The prelude's grep limits of refs and where.
const REFS_GREP_LIMIT: i64 = 5000;
const WHERE_GREP_LIMIT: i64 = 2000;
/// Files the refs summary names.
const REFS_FILES_SHOWN: usize = 10;
const REFS_NAME_ERROR = "refs{name=\"parse_args\", path=\"src\"}: name is one identifier";
const WHERE_TEXT_ERROR = "where{text=\"no such file\", path=\"src\"}: text is the literal text " ++
    "to find";

const ReferenceKind = enum { definition, call, use };

/// The first grep of where and refs as the reference sends it: a plain literal grep of the path
/// ("." when it is nil or false) with no expansion; its text lists the hit lines.
fn literal_grep(
    c: Call,
    pattern: Value,
    path: Value,
    glob: Value,
    limit: i64,
) LuaFailure![]const u8 {
    const ev = c.ev;
    const grep_args = try new_table(ev);
    try put(ev, grep_args, "pattern", pattern);
    if (value.truthy(path)) try put(ev, grep_args, "path", path) else try put_text(
        ev,
        grep_args,
        "path",
        ".",
    );
    try put(ev, grep_args, "glob", glob);
    try put(ev, grep_args, "literal", value.TRUE);
    try put(ev, grep_args, "limit", value.int_value(limit));
    try put_text(ev, grep_args, "expand", "none");
    return tostring(ev, try c.call_tool("grep", value.table_value(grep_args), false));
}

/// The count of the decimal digits at the start of `text`.
fn digit_count(text: []const u8) usize {
    for (text, 0..) |ch, index| {
        if (!std.ascii.isDigit(ch)) return index;
    }
    return text.len;
}

fn contains_text(list: []const []const u8, text: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

/// The extension of a path (its last dot and the word after it), or "".
fn path_extension(path: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return "";
    if (dot == path.len - 1) return "";
    for (path[dot + 1 ..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return "";
    }
    return path[dot..];
}

const RefsFile = struct {
    path: []const u8,
    total: u32 = 0,
    definition: u32 = 0,
    call: u32 = 0,
    use: u32 = 0,
};

fn refs_file_less(_: void, a: RefsFile, b: RefsFile) bool {
    if (a.total != b.total) return a.total > b.total;
    return std.mem.order(u8, a.path, b.path) == .lt;
}

// reference: src/cm_lib/tools.odin:1193
fn lua_refs(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = try wrapped(ev, lib.arg(args, 0), "name", null);
    if (!is_table(ev, given)) return c.fail("refs{...}: give a table with fields name, path");
    const fields = try c.named(given);
    const name_value = try c.required(fields, "name");
    if (name_value.kind != .string or name_value.n == 0) return c.fail(REFS_NAME_ERROR);
    const name = try text_of(ev, name_value);
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$') return c.fail(
            REFS_NAME_ERROR,
        );
    }
    const path = get(ev, fields, "path");
    const listed = try literal_grep(c, name_value, path, NIL, REFS_GREP_LIMIT);
    const default_path = if (value.truthy(path)) try tostring(ev, path) else ".";
    const paths = try new_list(ev);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // The grep result bounds the scan. Keep the first occurrence of each candidate path.
    var lines = std.mem.splitScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        const location = where_location(line) orelse continue;
        const candidate = if (location.path.len > 0) location.path else default_path;
        const entry = try seen.getOrPut(ev.arena, candidate);
        if (!entry.found_existing) {
            const index = value.raw_len(&ev.o, paths) + 1;
            try set_at(ev, paths, index, try value.str_copy(&ev.o, ev.arena, candidate));
        }
    }
    const query = try new_table(ev);
    try put(ev, query, "name", name_value);
    try put(ev, query, "paths", value.table_value(paths));
    const request = try new_table(ev);
    try put(ev, request, "refs", value.table_value(query));
    const answer = try c.call_tool("code_outline", value.table_value(request), false);
    const decoded = try json.decode(ev, answer);
    if (!is_table(ev, decoded)) return c.failf(
        "bad argument #1 to 'for iterator' (table expected, got {s})",
        .{type_word(ev, decoded)},
    );
    try summarize_refs(c, decoded.u.t, name_value, name);
    return lib.ret1(ev, text_result(ev, decoded.u.t));
}

fn summarize_refs(c: Call, out: TableId, name_value: Value, name: []const u8) LuaFailure!void {
    const ev = c.ev;
    const items = get(ev, out, "items");
    const count = if (is_table(ev, items)) value.raw_len(&ev.o, items.u.t) else 0;
    var files: std.ArrayList(RefsFile) = .empty;
    var indices: std.StringHashMapUnmanaged(usize) = .empty;
    var definition: ?TableId = null;
    var index: i64 = 1;
    while (index <= count) : (index += 1) {
        const item = at(ev, items.u.t, index);
        const path = try tostring(ev, try get_field(ev, item, "path"));
        const entry = try indices.getOrPut(ev.arena, path);
        if (!entry.found_existing) {
            entry.value_ptr.* = files.items.len;
            try files.append(ev.arena, .{ .path = path });
        }
        const file = &files.items[entry.value_ptr.*];
        file.total += 1;
        const kind = try get_field(ev, item, "kind");
        if (kind.kind != .string) continue;
        switch (std.meta.stringToEnum(ReferenceKind, try text_of(ev, kind)) orelse continue) {
            .definition => {
                file.definition += 1;
                if (definition == null) definition = item.u.t;
            },
            .call => file.call += 1,
            .use => file.use += 1,
        }
    }
    const answer = if (definition) |item|
        try lsp_references(c, files.items, item, name_value)
    else
        null;
    var source = get(ev, out, "source");
    if (answer) |lsp_text| {
        try put_text(ev, out, "text", lsp_text);
        source = try value.str_copy(&ev.o, ev.arena, "lsp");
    } else if (source.kind == .nil) {
        source = try value.str_copy(&ev.o, ev.arena, "tree-sitter");
    }
    try put(ev, out, "source", source);
    try refs_by_file(ev, out, files.items, count, name, try tostring(ev, source));
}

fn refs_by_file(
    ev: *Eval,
    out: TableId,
    files: []RefsFile,
    count: i64,
    name: []const u8,
    source: []const u8,
) LuaFailure!void {
    std.mem.sort(RefsFile, files, {}, refs_file_less);
    var summary: std.ArrayList(u8) = .empty;
    try summary.print(
        ev.arena,
        "{d} references of {s} in {d} files ({s})",
        .{ count, name, files.len, source },
    );
    const by_file = try new_list(ev);
    for (files, 0..) |file, index| {
        if (index < REFS_FILES_SHOWN) {
            try summary.appendSlice(ev.arena, if (index == 0) ": " else "; ");
            try summary.print(ev.arena, "{s} {d} ({d} def, {d} call, {d} use)", .{
                file.path, file.total, file.definition, file.call, file.use,
            });
        }
        const row = try new_table(ev);
        try put_text(ev, row, "path", file.path);
        try put(ev, row, "total", value.int_value(file.total));
        try put(ev, row, "definition", value.int_value(file.definition));
        try put(ev, row, "call", value.int_value(file.call));
        try put(ev, row, "use", value.int_value(file.use));
        try set_at(ev, by_file, @intCast(index + 1), value.table_value(row));
    }
    if (files.len > REFS_FILES_SHOWN) try summary.print(
        ev.arena,
        "; {d} more files",
        .{files.len - REFS_FILES_SHOWN},
    );
    try put(ev, out, "by_file", value.table_value(by_file));
    try put_text(ev, out, "summary", summary.items);
}

/// An LSP answer replaces only the text and source, and only for one language.
fn lsp_references(
    c: Call,
    files: []const RefsFile,
    definition: TableId,
    name: Value,
) LuaFailure!?[]const u8 {
    const ev = c.ev;
    if (!c.has_tool("lsp")) return null;
    const path = get(ev, definition, "path");
    const extension = path_extension(try tostring(ev, path));
    if (extension.len == 0) return null;
    for (files) |file| {
        if (!std.mem.eql(u8, path_extension(file.path), extension)) return null;
    }
    const request = try new_table(ev);
    try put_text(ev, request, "action", "references");
    try put(ev, request, "path", path);
    try put(ev, request, "line", get(ev, definition, "line"));
    try put(ev, request, "symbol", name);
    const answer = try c.call_tool("lsp", value.table_value(request), true);
    if (!value.truthy(try get_field(ev, answer, "ok"))) return null;
    const raw_text = try get_field(ev, answer, "text");
    if (raw_text.kind != .string) return null;
    const text = try text_of(ev, raw_text);
    const digits = digit_count(text);
    if (digits == 0) return null;
    const suffix = text[digits..];
    if (std.mem.startsWith(u8, suffix, " reference in") or
        std.mem.startsWith(u8, suffix, " references in")) return text;
    return null;
}

// reference: src/cm_lib/tools.odin:972
fn lua_where(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = lib.arg(args, 0);
    const fields = try c.named(
        if (given.kind == .string) try wrapped(ev, given, "text", null) else given,
    );
    const needle = try c.required(fields, "text");
    if (needle.kind != .string or needle.n == 0) return c.fail(WHERE_TEXT_ERROR);
    const path = get(ev, fields, "path");
    const listed = try literal_grep(c, needle, path, get(ev, fields, "glob"), WHERE_GREP_LIMIT);
    const default_path = if (value.truthy(path)) path else try value.str_copy(&ev.o, ev.arena, ".");
    const hits = try new_list(ev);
    var count: i64 = 0;
    var lines = std.mem.splitScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        const location = where_location(line) orelse continue;
        const line_number = if (std.fmt.parseInt(i64, location.digits, 10)) |integer|
            value.int_value(integer)
        else |_| blk: {
            const decimal = std.fmt.parseFloat(f64, location.digits) catch continue;
            if (!std.math.isFinite(decimal)) continue;
            break :blk value.float_value(decimal);
        };
        const row = try new_table(ev);
        if (location.path.len == 0) try put(ev, row, "path", default_path) else try put_text(ev, row, "path", location.path);
        try put(ev, row, "line", line_number);
        count += 1;
        try set_at(ev, hits, count, value.table_value(row));
    }
    if (count == 0) {
        const out = try new_table(ev);
        try put_text(ev, out, "text", listed);
        try put(ev, out, "items", value.table_value(hits));
        try put(ev, out, "outside", value.table_value(try new_list(ev)));
        return lib.ret1(ev, text_result(ev, out));
    }
    const query = try new_table(ev);
    try put(ev, query, "text", needle);
    try put(ev, query, "hits", value.table_value(hits));
    try put(ev, query, "max", get(ev, fields, "max"));
    const request = try new_table(ev);
    try put(ev, request, "where", value.table_value(query));
    const answer = try c.call_tool("code_outline", value.table_value(request), false);
    const decoded = try json.decode(ev, answer);
    return lib.ret1(ev, if (is_table(ev, decoded)) text_result(ev, decoded.u.t) else decoded);
}

const WhereLocation = struct { path: []const u8, digits: []const u8 };

fn where_location(text: []const u8) ?WhereLocation {
    for (text, 0..) |byte, colon| {
        if (byte != ':') continue;
        const start = colon + 1;
        const end = start + digit_count(text[start..]);
        if (start < end and end < text.len and text[end] == ':') {
            if (colon == 0) break;
            return .{ .path = text[0..colon], .digits = text[start..end] };
        }
    }
    const end = digit_count(text);
    if (end == 0 or end == text.len or text[end] != ':') return null;
    return .{ .path = "", .digits = text[0..end] };
}

/// NAME of tools.NAME or async.NAME, else the name itself.
fn tool_part(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "tools.") or std.mem.startsWith(
        u8,
        name,
        "async.",
    )) return name["tools.".len..];
    return name;
}

/// The catalog entry for a bare discovery name, including tools that are not nested
/// and human-readable `mcp.<server>.<tool>` names.
fn discovery_tool(tools: []const catalog_module.Tool, name: []const u8) ?catalog_module.Tool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    if (std.mem.startsWith(u8, name, "mcp.")) {
        const rest = name["mcp.".len..];
        if (std.mem.indexOfScalar(u8, rest, '.')) |dot| {
            const want_srv = rest[0..dot];
            const want_mem = rest[dot + 1 ..];
            if (want_srv.len > 0 and want_mem.len > 0) {
                for (tools) |tool| {
                    if (catalog_module.mcp_display_parts(tool.name, tool.description)) |parts| {
                        if (catalog_module.mcp_part_eql(parts.server, want_srv) and
                            catalog_module.mcp_part_eql(parts.member, want_mem))
                        {
                            return tool;
                        }
                    }
                    if (std.mem.startsWith(u8, tool.name, "mcp__")) {
                        const raw = tool.name["mcp__".len..];
                        if (std.mem.indexOf(u8, raw, "__")) |sep| {
                            if (std.mem.eql(u8, raw[0..sep], want_srv) and
                                std.mem.eql(u8, raw[sep + 2 ..], want_mem))
                            {
                                return tool;
                            }
                        }
                    }
                }
            }
        }
    }
    return null;
}

/// The error of a name that is no tool or helper; a name with "model" in it also says where the
/// model ids are. It has no position: a script that catches it reads the same text.
fn unknown_tool(ev: *Eval, name: []const u8) LuaFailure {
    return eval.throw(ev, try unknown_tool_text(ev.arena, name));
}

fn unknown_tool_text(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const models = if (std.ascii.findIgnoreCase(name, "model") != null)
        " No tool lists models: subagent.code{model=\"provider/id\"} refuses an unknown id and " ++
            "names the connected ones."
    else
        "";
    return arena.print(
        "unknown tool: {s}; ALL_TOOLS lists available tool names and TOOL_CATALOG has their " ++
            "schemas.{s} This is a runtime discovery miss; do not replay earlier effects.",
        .{ name, models },
    );
}

/// The fields of a tool schema, sorted, and its required fields; null: no properties object.
pub const SchemaFields = struct {
    names: []const []const u8,
    required: []const []const u8,
    properties: std.json.ObjectMap,
};

pub fn schema_fields(arena: Allocator, schema_json: []const u8) Allocator.Error!?SchemaFields {
    return schema_fields_of(arena, try parse_schema(arena, schema_json));
}

fn parse_schema(arena: Allocator, schema_json: []const u8) Allocator.Error!Schema {
    return @import("host_json.zig").parse(arena, schema_json) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .null,
    };
}

fn schema_fields_of(arena: Allocator, parsed: Schema) Allocator.Error!?SchemaFields {
    const properties = schema_get(parsed, "properties");
    if (properties != .object) return null;
    const names = try arena.dupe([]const u8, properties.object.keys());
    std.mem.sort([]const u8, names, {}, text_less);
    var required: std.ArrayList([]const u8) = .empty;
    if (parsed.object.get("required")) |list| {
        if (list == .array) {
            for (list.array.items) |item| {
                if (item == .string) try required.append(arena, item.string);
            }
        }
    }
    return .{ .names = names, .required = required.items, .properties = properties.object };
}

fn text_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const Schema = std.json.Value;
const Report = std.ArrayList(u8);

fn schema_get(schema: Schema, key: []const u8) Schema {
    return if (schema == .object) schema.object.get(key) orelse .null else .null;
}

/// Render the catalog's JSON Schema subset, with descriptions only on top-level fields.
fn schema_type(arena: Allocator, schema: Schema, depth: u8, report: *Report) Allocator.Error!void {
    // Deeper types are shown as unknown. At six levels the recursive walk has bounded stack use.
    const depth_max = 5;
    if (schema != .object or depth > depth_max) return report.appendSlice(arena, "unknown");
    const any_of = schema_get(schema, "anyOf");
    const variants = if (any_of == .null) schema_get(schema, "oneOf") else any_of;
    const choices = schema_get(schema, "enum");
    if (variants == .array) {
        for (variants.array.items, 0..) |item, index| {
            if (index > 0) try report.appendSlice(arena, " | ");
            try schema_type(arena, item, depth + 1, report);
        }
        return;
    }
    if (choices == .array) {
        for (choices.array.items, 0..) |item, index| {
            if (index > 0) try report.appendSlice(arena, " | ");
            try report.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, item, .{}));
        }
        return;
    }
    const kind = schema_get(schema, "type");
    if (kind != .string) return report.appendSlice(arena, "unknown");
    const compound = std.StaticStringMap(enum { array, object }).initComptime(.{
        .{ "array", .array }, .{ "object", .object },
    }).get(kind.string) orelse return report.appendSlice(arena, kind.string);
    switch (compound) {
        .array => {
            try report.append(arena, '(');
            try schema_type(arena, schema_get(schema, "items"), depth + 1, report);
            try report.appendSlice(arena, ")[]");
        },
        .object => {
            try report.append(arena, '{');
            if (try schema_fields_of(arena, schema)) |fields| {
                for (fields.names, 0..) |name, index| {
                    if (index > 0) try report.appendSlice(arena, ", ");
                    const property = fields.properties.get(name).?;
                    const mark = if (contains_text(fields.required, name)) ":" else "?:";
                    try report.print(arena, "{s}{s}", .{ name, mark });
                    try schema_type(arena, property, depth + 1, report);
                    if (depth == 0) {
                        const description = schema_get(property, "description");
                        if (description == .string) try report.print(arena, " ({s})", .{description.string});
                    }
                }
            }
            try report.append(arena, '}');
        },
    }
}

const VERB_TOOLS = std.StaticStringMap(void).initComptime(.{
    .{"plan"}, .{"msg"}, .{"subagent"}, .{"wait"}, .{"edit"}, .{"grep"},
});

/// True when a unified bare-global tool (`edit`, `grep`, `run`) is backed by a callable
/// catalog tool in `tools`. Returns true for non-catalog helpers.
fn unified_tool_available(tools: []const catalog_module.Tool, name: []const u8) bool {
    const Unified = enum { edit, grep, run };
    const kind = std.meta.stringToEnum(Unified, name) orelse return true;
    return switch (kind) {
        .edit => if (discovery_tool(tools, "edit")) |t| t.nested_refusal == null else false,
        .grep => (if (discovery_tool(tools, "grep")) |t| t.nested_refusal == null else false) or
            (if (discovery_tool(tools, "find")) |t| t.nested_refusal == null else false),
        .run => (if (discovery_tool(tools, "bash")) |t| t.nested_refusal == null else false) or
            (if (discovery_tool(tools, "powershell")) |t| t.nested_refusal == null else false),
    };
}
const SIGNATURE_ALIAS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "re.find", "re" },        .{ "re.match", "re" }, .{ "re.gmatch", "re" }, .{ "re.gsub", "re" },
    .{ "string.format", "fmt" },
});

/// signature(name): the call form and a pointer to contract() when it has discovery data.
fn lua_signature(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const v = lib.arg(args, 0);
    if (v.kind != .string) return unknown_tool(ev, try text_of(ev, try meta.tostring_value(ev, v)));
    const name = try text_of(ev, v);
    const text = switch (try signature(ev.arena, c.context.catalog, name)) {
        .text => |text| text,
        .missing => |why| return eval.throw(ev, why),
    };
    // tools.NAME, NAME, and SIGNATURE_ALIAS give the same example and share one dedup slot.
    const bare = tool_part(name);
    const canonical = SIGNATURE_ALIAS.get(bare) orelse bare;
    const full = if (try session_example(ev.arena, c.context, canonical)) |example|
        try with_example(ev.arena, name, text, example)
    else
        text;
    const ref = try discovery_ref(ev, c.context, .signature, canonical, full, args);
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, ref orelse full));
}

/// The copy-paste call of a bare tool name (help.EXAMPLES, or synthesized from schema required
/// fields for catalog/MCP tools) in a run of an agent session; a run without a session gives
/// the recorded signature() and contract() texts unchanged.
fn session_example(
    arena: Allocator,
    context: *const Context,
    name: []const u8,
) Allocator.Error!?[]const u8 {
    if (context.discovery == null) return null;
    if (std.mem.startsWith(u8, name, "git.")) {
        if (std.meta.stringToEnum(git_ops.Verb, name["git.".len..])) |verb| {
            return verb.example_call();
        }
    }
    if (help.EXAMPLES.get(name)) |ex| return ex;
    const tool = discovery_tool(context.catalog, name) orelse return null;
    if (tool.nested_refusal != null) return null;
    return synthesize_tool_example(arena, tool);
}

const SchemaType = enum { string, integer, number, boolean, array, object };

const SCHEMA_TYPES = std.StaticStringMap(SchemaType).initComptime(.{
    .{ "string", .string },
    .{ "integer", .integer },
    .{ "number", .number },
    .{ "boolean", .boolean },
    .{ "array", .array },
    .{ "object", .object },
});

/// Synthesizes a compact copy-paste Lua call `text(tools.<name>{req1=..., ...})` from a tool's
/// JSON schema required fields (or up to 2 optional fields when none are required).
fn synthesize_tool_example(
    arena: Allocator,
    tool: catalog_module.Tool,
) Allocator.Error!?[]const u8 {
    const parsed = try parse_schema(arena, tool.schema_json);
    const fields = (try schema_fields_of(arena, parsed)) orelse
        return try arena.print("text(tools.{s}{{}})", .{tool.name});
    var w: std.ArrayList(u8) = .empty;
    try w.print(arena, "text(tools.{s}{{", .{tool.name});
    const list = if (fields.required.len > 0) fields.required else fields.names;
    const max_fields: usize = if (fields.required.len > 0) 4 else 2;
    const cap_fields = @min(list.len, max_fields);
    var added: usize = 0;
    for (list[0..cap_fields]) |field| {
        const prop = fields.properties.get(field) orelse continue;
        if (added > 0) try w.appendSlice(arena, ", ");
        try w.print(arena, "{s}=", .{field});
        const kind_v = schema_get(prop, "type");
        const placeholder = if (kind_v == .string)
            if (SCHEMA_TYPES.get(kind_v.string)) |st| switch (st) {
                .string => "\"...\"",
                .integer, .number => "1",
                .boolean => "true",
                .array => "{\"...\"}",
                .object => "{}",
            } else "\"...\""
        else
            "\"...\"";
        try w.appendSlice(arena, placeholder);
        added += 1;
        if (w.items.len >= 140) break;
    }
    try w.appendSlice(arena, "})");
    return w.items;
}

/// A signature with its `Example:` line before the library root line that ends it.
fn with_example(
    arena: Allocator,
    name: []const u8,
    text: []const u8,
    example: []const u8,
) Allocator.Error![]const u8 {
    const root_line = @import("root_signature.zig").of(name);
    const ends = std.mem.endsWith(u8, text, root_line);
    const body = if (ends) text[0 .. text.len - root_line.len] else text;
    return std.mem.concat(arena, u8, &.{ body, "\nExample: ", example, root_line });
}

/// The compact reference of a lookup whose full `text` an earlier run of the session gave; null:
/// give the full text (no session, the first lookup, a changed text, a repeat in this run, or
/// {full=true}).
fn discovery_ref(
    ev: *Eval,
    context: *const Context,
    kind: discovery.Lookup,
    name: []const u8,
    text: []const u8,
    args: []const Value,
) LuaFailure!?[]const u8 {
    const link = context.discovery orelse return null;
    const options = lib.arg(args, 1);
    if (options.kind == .table and value.truthy(value.raw_get_str(&ev.o, options.u.t, "full"))) {
        return null;
    }
    return switch (link.lookup(kind, name, text)) {
        .full => null,
        .seen => try discovery.compact_ref(ev.arena, kind, name),
    };
}

pub const Signature = union(enum) { text: []const u8, missing: []const u8 };

/// The same signature as the script helper, without the script result envelope.
pub fn signature(
    arena: Allocator,
    tools: []const catalog_module.Tool,
    name: []const u8,
) Allocator.Error!Signature {
    const bare = tool_part(name);
    const native = bare.len < name.len;
    const lookup_name = SIGNATURE_ALIAS.get(bare) orelse bare;
    const known = if ((native and VERB_TOOLS.has(lookup_name)) or
        !unified_tool_available(tools, lookup_name))
        null
    else
        help.SIGNATURES.get(lookup_name);
    var report: Report = .empty;
    if (known) |text| {
        try report.appendSlice(arena, text);
    } else if (std.mem.startsWith(u8, lookup_name, "git.")) {
        const verb = std.meta.stringToEnum(git_ops.Verb, lookup_name["git.".len..]) orelse
            return .{ .missing = try unknown_tool_text(arena, lookup_name) };
        try report.appendSlice(arena, verb.signature_line());
        try report.print(arena, help.DATA_POINTER, .{lookup_name});
        return .{ .text = report.items };
    } else if (discovery_tool(tools, lookup_name)) |tool| {
        try tool_signature(arena, tool, &report);
    } else return .{ .missing = try unknown_tool_text(arena, lookup_name) };

    const helper_args = help.ARGUMENTS.has(bare) or help.ARGS_OF.has(bare);
    const returns = help.RETURNS.has(bare);
    if (if (native) returns and !helper_args else returns or helper_args) {
        const label = if (native) try arena.print("tools.{s}", .{bare}) else bare;
        try report.print(arena, help.DATA_POINTER, .{label});
    }
    if (std.mem.eql(u8, bare, "scout")) try report.appendSlice(arena, help.SCOUT_RECIPES);
    const WORKFLOW_GUIDE_NAMES = std.StaticStringMap(void).initComptime(.{
        .{ "workflow", {} },
        .{ "workflow.start", {} },
        .{ "workflow.run", {} },
        .{ "workflow.resume", {} },
    });
    if (WORKFLOW_GUIDE_NAMES.has(bare)) try report.appendSlice(arena, help.WORKFLOW_GUIDE);
    try report.appendSlice(arena, @import("root_signature.zig").of(bare));
    return .{ .text = report.items };
}

fn tool_signature(arena: Allocator, tool: catalog_module.Tool, report: *Report) Allocator.Error!void {
    if (tool.nested_refusal) |reason| return report.print(arena, "{s}: {s}", .{ tool.name, reason });
    // The codemode catalog gives scout its discovery schema and guide, not the provider ones.
    const scout = std.mem.eql(u8, tool.name, "scout");
    try report.print(arena, "tools.{s}(args:", .{tool.name});
    const schema_json = if (scout) scout_schema(tool) else tool.schema_json;
    try schema_type(arena, try parse_schema(arena, schema_json), 0, report);
    try report.appendSlice(arena, ", options?:{structured?:boolean}) -> string (default) | ");
    if (help.STRUCTURED.get(tool.name)) |structured| {
        try report.appendSlice(arena, structured);
    } else {
        try report.appendSlice(arena, "{text:string, metadata?:{outcome?:string, count?:integer, " ++
            "task_id?:string|integer, mail_id?:string|integer, reply_to?:string|integer, plan?:integer}");
        if (std.mem.eql(u8, tool.name, "lsp")) try report.appendSlice(arena, ", navigation?:{items:{path:string, line:integer, column?:integer, " ++
            "name?:string, stale?:boolean}[], truncated:boolean}");
        try report.append(arena, '}');
    }
    try report.appendSlice(arena, " (structured=true); errors raise.");
    // Only scout and the coordination tools add their description; a native tool's form is
    // the call alone.
    const ToolInfo = enum { scout, subagent, msg, plan, claim, read_link, decisions };
    if (std.meta.stringToEnum(ToolInfo, tool.name)) |info| {
        const description = if (info == .scout and shipped_scout(tool))
            help.SCOUT_QUERY_GUIDE
        else
            tool.description;
        try report.print(arena, "\n{s}", .{description});
        if (info == .plan) try report.appendSlice(arena, help.PLAN_ACTIONS);
    }
}

fn text_list(ev: *Eval, texts: []const []const u8) LuaFailure!Value {
    const list = try new_list(ev);
    for (texts, 1..) |text, i| try set_at(ev, list, @intCast(i), try value.str_copy(&ev.o, ev.arena, text));
    return value.table_value(list);
}

/// contract(name): the argument variants and return modes, as both data and text.
fn lua_contract(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const v = lib.arg(args, 0);
    if (v.kind != .string) return c.failf("{s}(\"read\"): give a tool or helper name", .{c.name()});
    const full_name = try text_of(ev, v);
    const name = tool_part(full_name);
    const native = name.len < full_name.len;
    const args_of = help.ARGS_OF.get(name);
    const want = if (native) name else args_of orelse name;
    const tool = if (discovery_tool(c.context.catalog, want)) |entry|
        (if (entry.nested_refusal == null) entry else null)
    else
        null;
    const git_verb: ?git_ops.Verb = if (!native and std.mem.startsWith(u8, name, "git."))
        std.meta.stringToEnum(git_ops.Verb, name["git.".len..])
    else
        null;
    const helper_args = if (native or !unified_tool_available(c.context.catalog, name))
        null
    else
        help.ARGUMENTS.get(name);
    const is_helper = !native and
        (helper_args != null or args_of != null or git_verb != null or tool == null);
    if (native and tool == null) return eval.throw(ev, try ev.arena.print(
        "contract: unknown tool tools.{s}; ALL_TOOLS lists the tools",
        .{name},
    ));
    const has_help = helper_args != null or args_of != null or git_verb != null or
        (unified_tool_available(c.context.catalog, name) and help.SIGNATURES.has(name));
    if (is_helper and !has_help) {
        if (!value.truthy(get(ev, ev.globals, name))) return eval.throw(ev, try ev.arena.print(
            "contract: unknown tool or helper {s}; ALL_TOOLS lists the tools, signature(NAME) the helpers",
            .{name},
        ));
    }

    const out = try new_table(ev);
    const data = try new_table(ev);
    var report: Report = .empty;
    if (helper_args) |arguments| {
        try helper_arguments(ev, data, name, arguments, &report);
    } else if (git_verb) |verb| {
        const variant = [_]help.Variant{.{ .fields = verb.allowed_fields(), .required = &.{} }};
        try helper_arguments(ev, data, name, .{ .variants = &variant }, &report);
    } else {
        const has_schema = if (tool) |t| try tool_arguments(ev, data, name, t, !native and args_of != null, &report) else false;
        if (!has_schema) {
            try put(ev, data, "unknown", bool_value(true));
            try report.print(ev.arena, "{s} args: unknown (signature(\"{s}\") describes them)\n", .{ name, name });
        }
    }
    const own_returns = if (native and (args_of != null or help.ARGUMENTS.has(name)))
        null
    else if (git_verb != null)
        "{\"default\":{\"type\":\"table\",\"fields\":[\"ok\",\"exit\",\"action\"," ++
            "\"sha\",\"branch\",\"changed\",\"conflicts\",\"stdout\",\"stderr\",\"text\"]}}"
    else
        help.RETURNS.get(name);
    const returns_json = own_returns orelse if (is_helper) help.UNKNOWN_RETURNS_JSON else help.TOOL_RETURNS_JSON;
    const returns = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, returns_json));
    try contract_returns(ev, name, returns.u.t, &report);
    try put_text(ev, out, "name", name);
    try put_text(ev, out, "kind", if (is_helper) "helper" else "tool");
    try put(ev, out, "args", value.table_value(data));
    try put(ev, out, "returns", returns);
    const canonical = SIGNATURE_ALIAS.get(name) orelse name;
    if (try session_example(ev.arena, c.context, canonical)) |example| {
        try put_text(ev, out, "example", example);
        try report.print(ev.arena, "\nExample: {s}", .{example});
    }
    const ref = try discovery_ref(ev, c.context, .contract, canonical, report.items, args);
    try put_text(ev, out, "text", ref orelse report.items);
    return lib.ret1(ev, text_result(ev, out));
}

/// Build the structured helper variants and their display in declaration order.
fn helper_arguments(ev: *Eval, data: TableId, name: []const u8, arguments: help.Arguments, report: *Report) LuaFailure!void {
    const source = "helper check";
    try put_text(ev, data, "source", source);
    try put(ev, data, "lenient", bool_value(arguments.lenient));
    const variants = try new_list(ev);
    for (arguments.variants, 1..) |variant, index| {
        const row = try new_table(ev);
        try put(ev, row, "fields", try text_list(ev, variant.fields));
        const required = if (variant.required) |fields| try text_list(ev, fields) else value.table_value(ev.json_null);
        try put(ev, row, "required", required);
        try set_at(ev, variants, @intCast(index), value.table_value(row));
        try report.print(ev.arena, "{s} args", .{name});
        if (arguments.variants.len > 1) try report.print(ev.arena, " {d}", .{index});
        try report.print(ev.arena, " ({s}{s}{s}): {{", .{
            source,
            if (variant.required == null) "; required: unknown" else "",
            if (arguments.lenient) "; unknown fields dropped with a note" else "",
        });
        for (variant.fields, 0..) |field, field_index| {
            if (field_index > 0) try report.appendSlice(ev.arena, ", ");
            try report.appendSlice(ev.arena, field);
            if (variant.required) |fields| {
                if (!contains_text(fields, field)) try report.append(ev.arena, '?');
            }
        }
        try report.appendSlice(ev.arena, "}\n");
    }
    try put(ev, data, "variants", value.table_value(variants));
}

// Only the shipped receiver needs a more detailed discovery form than its call schema.
fn shipped_scout(tool: catalog_module.Tool) bool {
    return std.mem.eql(u8, tool.schema_json, @import("../scout/tool.zig").SCHEMA);
}

fn scout_schema(tool: catalog_module.Tool) []const u8 {
    return if (shipped_scout(tool)) help.SCOUT_QUERY_SCHEMA else tool.schema_json;
}

fn tool_arguments(ev: *Eval, data: TableId, name: []const u8, tool: catalog_module.Tool, args_of: bool, report: *Report) LuaFailure!bool {
    const target = catalog_module.CallName.decode(tool.name);
    const scout = target == .scout;
    const schema = try parse_schema(
        ev.arena,
        if (scout) scout_schema(tool) else tool.schema_json,
    );
    const fields = try schema_fields_of(ev.arena, schema) orelse return false;
    const source = if (scout) "scout discovery schema" else if (args_of)
        try ev.arena.print("tools.{s} schema", .{tool.name})
    else
        "native schema";
    const types = try new_table(ev);
    const variant = try new_table(ev);
    const variants = try new_list(ev);
    const provided = schema_get(schema, "required");
    try put(ev, variant, "fields", if (fields.names.len > 0) try text_list(ev, fields.names) else value.table_value(try new_table(ev)));
    try put(ev, variant, "required", if (provided == .array) try text_list(ev, fields.required) else value.table_value(try new_table(ev)));
    try set_at(ev, variants, 1, value.table_value(variant));
    try report.print(ev.arena, "{s} args ({s}): {{", .{ name, source });
    for (fields.names, 0..) |field, index| {
        if (index > 0) try report.appendSlice(ev.arena, ", ");
        const mark = if (contains_text(fields.required, field)) ":" else "?:";
        try report.print(ev.arena, "{s}{s}", .{ field, mark });
        const type_start = report.items.len;
        try schema_type(ev.arena, fields.properties.get(field).?, 1, report);
        try put_text(ev, types, field, report.items[type_start..]);
    }
    try report.appendSlice(ev.arena, "}\n");
    try put_text(ev, data, "source", source);
    // Read checks fields but ignores unrecognized optional fields with a note.
    const strict = tool.strict and !(target == .builtin and target.builtin == .read);
    try put(ev, data, "strict", bool_value(strict));
    try put(ev, data, "types", value.table_value(types));
    try put(ev, data, "variants", value.table_value(variants));
    return true;
}

// Return data is constant JSON. These readers do not change the Lua byte store.
fn data_text(ev: *Eval, table: TableId, key: []const u8) []const u8 {
    const v = get(ev, table, key);
    return if (v.kind == .string) value.as_str(&ev.o, v) else "";
}

fn return_fields(ev: *Eval, report: *Report, description: TableId) Allocator.Error!void {
    try report.append(ev.arena, '{');
    var first = true;
    for ([_][]const u8{ "required", "optional" }, [_][]const u8{ "", "?" }) |key, mark| {
        const list = get(ev, description, key);
        if (list.kind != .table) continue;
        const count: usize = @intCast(value.raw_len(&ev.o, list.u.t));
        for (0..count) |index| {
            if (!first) try report.appendSlice(ev.arena, ", ");
            first = false;
            const field = at(ev, list.u.t, @intCast(index + 1));
            try report.print(ev.arena, "{s}{s}", .{ value.as_str(&ev.o, field), mark });
        }
    }
    try report.append(ev.arena, '}');
}

fn return_item(ev: *Eval, report: *Report, description: TableId) Allocator.Error!void {
    const item = get(ev, description, "item");
    if (item.kind == .table) {
        try report.appendSlice(ev.arena, " item ");
        try return_fields(ev, report, item.u.t);
    }
}

const RETURN_SHAPES = std.StaticStringMap(enum { string, map, values }).initComptime(.{
    .{ "string", .string }, .{ "map", .map }, .{ "values", .values },
});

fn contract_returns(ev: *Eval, name: []const u8, modes: TableId, report: *Report) Allocator.Error!void {
    const count: usize = @intCast(value.raw_len(&ev.o, modes));
    for (0..count) |index| {
        if (index > 0) try report.append(ev.arena, '\n');
        const description = at(ev, modes, @intCast(index + 1)).u.t;
        const mode = data_text(ev, description, "mode");
        const unknown = value.truthy(get(ev, description, "unknown"));
        if (unknown and mode.len == 0) {
            try report.print(ev.arena, "{s} returns: unknown (signature(\"{s}\") describes it)", .{ name, name });
            continue;
        }
        try report.print(ev.arena, "{s} returns {s} ({s}): ", .{ name, mode, data_text(ev, description, "when") });
        if (unknown) {
            try report.appendSlice(ev.arena, "table, fields unknown");
            continue;
        }
        switch (RETURN_SHAPES.get(data_text(ev, description, "shape")) orelse {
            try return_fields(ev, report, description);
            try return_item(ev, report, description);
            continue;
        }) {
            .string => try report.appendSlice(ev.arena, "string"),
            .map => {
                try report.appendSlice(ev.arena, "{[id]=");
                try return_fields(ev, report, description);
                try report.append(ev.arena, '}');
                try return_item(ev, report, description);
            },
            .values => try return_values(ev, report, get(ev, description, "values").u.t),
        }
    }
    for (0..count) |index| {
        const description = at(ev, modes, @intCast(index + 1)).u.t;
        const note = get(ev, description, "note");
        if (note.kind == .string) try report.print(ev.arena, "\n{s}", .{value.as_str(&ev.o, note)});
    }
}

fn return_values(ev: *Eval, report: *Report, values: TableId) Allocator.Error!void {
    const count: usize = @intCast(value.raw_len(&ev.o, values));
    for (0..count) |index| {
        if (index > 0) try report.appendSlice(ev.arena, ", ");
        const result = at(ev, values, @intCast(index + 1)).u.t;
        try report.print(ev.arena, "{s}:{s}", .{ data_text(ev, result, "name"), data_text(ev, result, "type") });
        if (value.truthy(get(ev, result, "required"))) {
            try report.append(ev.arena, ' ');
            try return_fields(ev, report, result);
        }
        try return_item(ev, report, result);
    }
}

// ---- processes and checks

/// {paths={...}} of a list.
fn paths_table(ev: *Eval, paths: Value) LuaFailure!Value {
    const t = try new_table(ev);
    try put(ev, t, "paths", paths);
    return value.table_value(t);
}

/// The outcome a check tool's details name (`outcome`); codemode admits clean and diagnostics as
/// answered outcomes.
const check_outcome = @import("../checks/outcome.zig");

/// check{paths} or check(path) or check{path, ...}: ok, text, items of the check tool. ok: the
/// outcome is clean, or no check covers the files ("no check for: ") and the outcome is not
/// diagnostics. items: the details' items, else the diagnostic lines of the text. A tool error
/// is the text with ok false: diagnostics and failed checks do not raise.
fn lua_check(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    try c.tool_for();
    var t = lib.arg(args, 0);
    if (t.kind == .string) {
        const list = try new_list(ev);
        try set_at(ev, list, 1, t);
        t = try paths_table(ev, value.table_value(list));
    } else if (is_table(ev, t) and at(ev, t.u.t, 1).kind != .nil and get(
        ev,
        t.u.t,
        "paths",
    ).kind == .nil) {
        t = try paths_table(ev, t);
    } else if (is_table(ev, t) and at(ev, t.u.t, 1).kind != .nil) {
        const why = "check: every argument needs a name, as in {path=\"a\", offset=10}; a value " ++
            "without name= was given";
        return lib.ret3(
            ev,
            value.FALSE,
            try value.str_copy(&ev.o, ev.arena, why),
            value.table_value(try new_list(ev)),
        );
    }
    if (is_table(ev, t)) {
        const named = try c.named(t);
        const paths = get(ev, named, "paths");
        if (paths.kind == .string) {
            const list = try new_list(ev);
            try set_at(ev, list, 1, paths);
            t = try paths_table(ev, value.table_value(list));
        }
    }
    const r = try c.call_tool("check", t, true);
    const answered = value.truthy(try get_field(ev, r, "ok"));
    const text = try get_field(ev, r, "text");
    const report = try text_of(ev, text);
    const said = try get_field(ev, r, "outcome");
    const outcome = if (said.kind == .string)
        check_outcome.tag_from_wire(value.as_str(&ev.o, said))
    else
        null;
    const uncovered = std.mem.startsWith(
        u8,
        report,
        "no check for: ",
    ) and outcome != .diagnostics and std.mem.find(u8, report, "; not a clean result)") == null;
    const ok = answered and (outcome == .clean or uncovered);
    const parsed_items = try check_items.parse(ev.arena, report);
    var report_value = text;
    if (!ok) {
        if (c.context.checks.io) |io| {
            const enriched = try check_items.attach_snippets(
                ev.arena,
                io,
                c.context.root,
                report,
                parsed_items,
            );
            if (enriched.ptr != report.ptr) {
                report_value = try value.str_copy(&ev.o, ev.arena, enriched);
            }
        }
    }
    var items = try get_field(ev, r, "items");
    if (!is_table(ev, items)) items = try check_items_value(ev, parsed_items);
    return lib.ret3(ev, bool_value(ok), report_value, items);
}

/// The items of a check report as a list of tables.
fn check_items_value(ev: *Eval, items: []const check_items.Item) LuaFailure!Value {
    const list = try new_list(ev);
    for (items, 1..) |it, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "path", it.path);
        if (it.line) |n| try put(ev, row, "line", value.int_value(n));
        if (it.col) |n| try put(ev, row, "col", value.int_value(n));
        try put_text(ev, row, "severity", it.severity);
        try put_text(ev, row, "message", it.message);
        if (it.symbol) |s| {
            try put_text(ev, row, "symbol", s);
            try put_text(ev, row, "symbol_kind", it.symbol_kind);
        }
        if (it.signature) |s| try put_text(ev, row, "signature", s);
        if (it.source.len > 0) try put_text(ev, row, "source", it.source);
        try set_at(ev, list, @intCast(i), value.table_value(row));
    }
    return value.table_value(list);
}

/// tests{packages=, names=, seconds=} or tests('pkg'): the project's tests runner of
/// checks.json, run by one bash call; its output is parsed here.
fn lua_tests(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_runner(ev, args, f, .tests);
}

/// headless{scripts=, seconds=} or headless('script'): the project's headless runner.
fn lua_headless(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_runner(ev, args, f, .headless);
}

/// The additional names for the test name filter.
const FilterAlias = enum { filter, only, run };

fn lua_runner(
    ev: *Eval,
    args: []const Value,
    f: FuncId,
    kind: checks_config.Kind,
) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const list_key = switch (kind) {
        .tests => "packages",
        .headless => "scripts",
    };
    var items: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var seconds = NIL;
    const a = lib.arg(args, 0);
    if (a.kind == .string) {
        try items.append(ev.arena, try text_of(ev, a));
    } else if (is_table(ev, a)) {
        // Separate the positional list and aliases before the common named-field check.
        const fields = try new_table(ev);
        var filter = get(ev, a.u.t, "names");
        if (kind == .tests and filter.kind == .nil) {
            for ([_][]const u8{ "filter", "only", "run" }) |alias| {
                filter = get(ev, a.u.t, alias);
                if (filter.kind != .nil) break;
            }
        }
        var key = NIL;
        while (value.table_next(&ev.o, a.u.t, key)) |next| {
            if (next.k.kind == .nil) break;
            key = next.k;
            if (key.kind != .string) continue;
            const k = try text_of(ev, key);
            if (kind == .tests) {
                if (std.meta.stringToEnum(FilterAlias, k) != null) continue;
            }
            try put(ev, fields, k, next.v);
        }
        if (kind == .tests and filter.kind != .nil) try put(ev, fields, "names", filter);
        const checked = try c.named(value.table_value(fields));
        const list = get(ev, checked, list_key);
        try strings_into(ev, &items, if (list.kind == .nil) a else list);
        try strings_into(ev, &names, get(ev, checked, "names"));
        seconds = get(ev, checked, "seconds");
    } else if (value.truthy(a)) {
        return eval.throw(ev, try ev.arena.print(
            "attempt to index a {s} value (local 'a')",
            .{value.type_name(a)},
        ));
    }
    const result = try test_run_route(c, kind, items.items, names.items, seconds);
    return lib.ret1(ev, text_result(ev, result));
}

/// A table that json.encode writes as an object, also when it is empty.
fn new_object(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .object);
}

/// The strings as a list; none: nil, so the call's JSON has no field.
fn list_or_nil(ev: *Eval, texts: []const []const u8) LuaFailure!Value {
    if (texts.len == 0) return NIL;
    const list = try new_list(ev);
    for (texts, 1..) |text, i| {
        try set_at(ev, list, @intCast(i), try value.str_copy(&ev.o, ev.arena, text));
    }
    return value.table_value(list);
}

/// "attempt to index a X value (what)", as Lua raises it for a value that is not a table.
fn index_error(c: Call, v: Value, what: []const u8) LuaFailure {
    return c.failf("attempt to index a {s} value ({s})", .{ value.type_name(v), what });
}

/// tests{} and headless{}: the runner's command from the host tool test_run, its run with
/// bash, then the report of its log from test_run parse. A parse that fails gives a FAIL
/// report with its error (the command never ran: a lock, a sandbox refusal).
fn test_run_route(
    c: Call,
    kind: checks_config.Kind,
    items: []const []const u8,
    names: []const []const u8,
    seconds: Value,
) LuaFailure!TableId {
    const ev = c.ev;
    const args = try list_or_nil(ev, items);
    const filter = try list_or_nil(ev, names);
    const command_args = try new_table(ev);
    try put_text(ev, command_args, "action", "command");
    try put_text(ev, command_args, "kind", @tagName(kind));
    try put(ev, command_args, "args", args);
    try put(ev, command_args, "names", filter);
    try put(ev, command_args, "seconds", seconds);
    const c1 = try c.call_tool_with("test_run", value.table_value(command_args), .test_runner);
    if (!value.truthy(try get_field(ev, c1, "ok"))) {
        const why = try text_of(ev, try get_field(ev, c1, "text"));
        return c.context.tool_error(ev, .test_run_call, why);
    }
    const spec = try json.decode(ev, try get_field(ev, c1, "text"));
    if (!is_table(ev, spec)) return index_error(c, spec, "local 'spec'");
    const log = try get_field(ev, spec, "log");
    const bash_args = try new_table(ev);
    try put(ev, bash_args, "command", try get_field(ev, spec, "command"));
    try put(ev, bash_args, "timeout", try get_field(ev, spec, "timeout"));
    const b = try c.call_tool_with("bash", value.table_value(bash_args), .test_runner);
    const bash_ok = value.truthy(try get_field(ev, b, "ok"));
    const bash_error = if (bash_ok) "" else try text_of(ev, try get_field(ev, b, "text"));
    const parse_args = try new_table(ev);
    try put_text(ev, parse_args, "action", "parse");
    try put_text(ev, parse_args, "kind", @tagName(kind));
    try put(ev, parse_args, "args", args);
    try put(ev, parse_args, "names", filter);
    try put(ev, parse_args, "log", log);
    // A timeout or a cancel: the report names which.
    if (!bash_ok) try put_text(ev, parse_args, "stopped", bash_error);
    const p = try c.call_tool_with("test_run", value.table_value(parse_args), .test_runner);
    if (!value.truthy(try get_field(ev, p, "ok"))) {
        const why = if (bash_ok) try text_of(ev, try get_field(ev, p, "text")) else bash_error;
        return parse_failed(ev, log, why);
    }
    const report = try json.decode(ev, try get_field(ev, p, "text"));
    if (!is_table(ev, report)) return index_error(c, report, "local 'r'");
    const r = report.u.t;
    // The outcome pieces (codemode.zig outcome_test_run): a note for the report's text.
    const note = get(ev, r, "outcome_note");
    if (note.kind == .string) {
        const text = try text_of(ev, get(ev, r, "text"));
        const noted = try std.mem.concat(ev.arena, u8, &.{ text, try text_of(ev, note) });
        try put_text(ev, r, "text", noted);
        try put(ev, r, "outcome_note", NIL);
    }
    try put(ev, r, "ms", try get_field(ev, b, "ms"));
    if (!bash_ok) {
        try put_text(ev, r, "error", bash_error);
        // A timeout: bash's text ends with the stuck process's stack.
        if (std.mem.find(u8, bash_error, "\nstack of ")) |at_stack| {
            const stack = bash_error[at_stack + 1 ..];
            try put_text(ev, r, "stack", stack);
            const text = try text_of(ev, get(ev, r, "text"));
            try put_text(ev, r, "text", try std.mem.concat(ev.arena, u8, &.{ text, "\n", stack }));
        }
    }
    try frames_default(c, r);
    try put(ev, r, "exit", get(ev, r, "exit_code"));
    return r;
}

/// The report of a run whose log test_run parse could not read: `why` says what stopped it.
fn parse_failed(ev: *Eval, log: Value, why: []const u8) LuaFailure!TableId {
    const r = try new_table(ev);
    try put(ev, r, "ok", value.FALSE);
    for ([_][]const u8{ "passed", "failed", "skipped", "cached" }) |field| {
        try put(ev, r, field, value.int_value(0));
    }
    try put(ev, r, "timed_out", value.FALSE);
    try put(ev, r, "exit_code", value.int_value(-1));
    try put(ev, r, "exit", value.int_value(-1));
    try put(ev, r, "log", log);
    for ([_][]const u8{ "failures", "leaks", "results" }) |field| {
        try put(ev, r, field, value.table_value(try new_object(ev)));
    }
    try put_text(ev, r, "error", why);
    try put_text(ev, r, "text", try std.mem.concat(ev.arena, u8, &.{ "FAIL: ", why }));
    return r;
}

/// Each listed failure of a report gets frames, an empty table when the report dropped them
/// (test_run's JSON drops the frames of a big report).
fn frames_default(c: Call, r: TableId) LuaFailure!void {
    const ev = c.ev;
    const failures = get(ev, r, "failures");
    if (failures.kind == .nil) return;
    if (!is_table(ev, failures)) return c.failf(
        "bad argument #1 to 'for iterator' (table expected, got {s})",
        .{value.type_name(failures)},
    );
    const count = value.raw_len(&ev.o, failures.u.t);
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const f = at(ev, failures.u.t, i);
        if (!is_table(ev, f)) return index_error(c, f, "local 'f'");
        if (get(ev, f.u.t, "frames").kind == .nil) {
            try put(ev, f.u.t, "frames", value.table_value(try new_object(ev)));
        }
    }
}

/// The strings of a string or of a list of strings, appended to `out`.
fn strings_into(ev: *Eval, out: *std.ArrayList([]const u8), v: Value) LuaFailure!void {
    if (v.kind == .string) return out.append(ev.arena, try text_of(ev, v));
    if (!is_table(ev, v)) return;
    const count = value.raw_len(&ev.o, v.u.t);
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const x = at(ev, v.u.t, i);
        if (x.kind == .string) try out.append(ev.arena, try text_of(ev, x));
    }
}

/// One run of the `kind` runner of checks.json for `items` and `names`: the command goes to
/// one bash call, and its whole output (the spill file when bash cut it) to the runner's
/// parser. The result: ok, the counts, exit, ms, the failures and the report text.
fn run_runner(
    c: Call,
    kind: checks_config.Kind,
    items_given: []const []const u8,
    names: []const []const u8,
    seconds: Value,
) LuaFailure!TableId {
    const ev = c.ev;
    const arena = ev.arena;
    c.context.checks = try c.context.checks.reread(arena);
    const r = c.context.checks.runner(@tagName(kind)) orelse {
        const message = try arena.print(
            "test_run: the project has no {s} runner in .ymir/checks.json: run the project's own " ++
                "test command with bash. A runner can be added there{s} (formats: {s}).",
            .{
                @tagName(kind),
                if (kind == .tests) try c.context.checks.example(arena) else "",
                try lua_parsers.format_names(arena, c.context.checks.parsers),
            },
        );
        return c.context.tool_error(ev, .test_run, message);
    };
    const items = try arena.alloc([]const u8, items_given.len);
    for (items_given, items) |x, *y| y.* = if (kind == .tests) checks_config.package_name(
        r.dirs,
        x,
    ) else x;
    const format = runner_format(kind, r);
    if (std.meta.stringToEnum(test_report.Format, format) == null and
        c.context.checks.parser(format) == null)
    {
        const formats = try lua_parsers.format_names(arena, c.context.checks.parsers);
        return c.failf("test_run: runner {t}: unknown format {s} ({s})", .{
            kind, try std.json.Stringify.valueAlloc(arena, format, .{}), formats,
        });
    }
    const command = try checks_config.words(arena, r, items, names);
    const default_s: i64 = if (r.timeout_s > 0) r.timeout_s else switch (kind) {
        .tests => TESTS_TIMEOUT_S,
        .headless => HEADLESS_TIMEOUT_S,
    };
    const timeout = switch (seconds.kind) {
        .int => if (seconds.u.i > 0) seconds else value.int_value(default_s),
        .float => if (seconds.u.f > 0) seconds else value.int_value(default_s),
        else => value.int_value(default_s),
    };
    // The speculative run of this command on this tree gives its result (SpecTests.zig).
    var bash_command = command;
    if (c.context.spec) |link| if (kind == .tests) {
        link.state.note_tested(link.io);
        if (try SpecTests.claim(link, arena, command)) |claimed| bash_command = claimed;
        const timeout_s: i64 = switch (timeout.kind) {
            .int => timeout.u.i,
            .float => @intFromFloat(@ceil(timeout.u.f)),
            else => default_s,
        };
        if (link.on) try link.state.set_last(link.gpa, link.io, command, timeout_s);
    };
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", bash_command);
    try put(ev, bash_args, "timeout", timeout);
    const b = try c.call_tool_with("bash", value.table_value(bash_args), .test_runner);
    const ran = try runner_report(c, kind, r, command, b, items, names);
    if (c.context.outcome_note) |note_of| {
        if (ran.parsed) {
            const text = try text_of(ev, try get_field(ev, value.table_value(ran.table), "text"));
            const note = try note_of(ev, ran.ok, try report_places(arena, ran, text));
            if (note.len > 0) {
                const noted = try std.mem.concat(arena, u8, &.{ text, note });
                try put_text(ev, ran.table, "text", noted);
            }
        }
    }
    if (c.context.coordination) |coordination| {
        if (coordination.test_record) |record| {
            const exit = try get_field(ev, b, "exit");
            const stopped = value.truthy(try get_field(ev, b, "killed"));
            if (exit.kind == .int and !stopped) {
                const red_green = @import("../subagent/red_green.zig");
                const failed = try arena.alloc([]const u8, ran.failures.len);
                for (ran.failures, failed) |item, *id| {
                    id.* = try red_green.failure_id(arena, item.pkg, item.name);
                }
                const passed = get(ev, ran.table, "passed").u.i;
                try record(coordination.context, arena, .{
                    .kind = switch (kind) {
                        .tests => .tests,
                        .headless => .headless,
                    },
                    .cmd = command,
                    .items = items_given,
                    .names = names,
                    .ok = ran.ok,
                    .exit = exit.u.i,
                    .passed = @intCast(passed),
                    .failed = failed,
                });
            }
        }
    }
    if (c.context.amend) |amend| {
        const list: ?[]const []const u8 = if (items_given.len > 0) items_given else null;
        const call: RunnerCall = .{
            .packages = if (kind == .tests) list else null,
            .scripts = if (kind == .headless) list else null,
            .names = if (names.len > 0) names else null,
        };
        const args_json = try std.json.Stringify.valueAlloc(
            arena,
            call,
            .{ .emit_null_optional_fields = false },
        );
        const kept = try guide_failures(
            arena,
            ran.failures[0..@min(ran.failures.len, GUIDE_FAILURES_MAX)],
        );
        // The record replaces the runner's bash call: a failed run keeps that call's text,
        // where the guide finds the failure's place.
        const output = if (value.truthy(try get_field(ev, b, "ok")))
            ""
        else
            try text_of(ev, try get_field(ev, b, "text"));
        const report_json = try std.json.Stringify.valueAlloc(
            arena,
            .{ .ok = ran.ok, .failures = kept, .command = command, .output = output },
            .{},
        );
        try amend(ev, 1, @tagName(kind), args_json, report_json, !ran.ok);
    }
    return ran.table;
}

/// The failures of a runner's report the guide's record keeps: its composites read the first.
const GUIDE_FAILURES_MAX = 3;

/// A failure in the guide's record: its place, message and frames, without the source that
/// the model's report adds.
const GuideFailure = struct {
    name: []const u8,
    pkg: []const u8,
    path: []const u8,
    line: u32,
    message: []const u8,
    log_excerpt: []const u8,
    finished: bool,
    frames: []const GuideFrame,
};

const GuideFrame = struct { path: []const u8, line: u32, symbol: []const u8 };

fn guide_failures(
    arena: Allocator,
    failures: []const test_report.Failure,
) Allocator.Error![]const GuideFailure {
    const out = try arena.alloc(GuideFailure, failures.len);
    for (failures, out) |f, *g| {
        const frames = try arena.alloc(GuideFrame, f.frames.len);
        for (f.frames, frames) |x, *y| {
            y.* = .{ .path = x.path, .line = x.line, .symbol = x.symbol };
        }
        g.* = .{
            .name = f.name,
            .pkg = f.pkg,
            .path = f.path,
            .line = f.line,
            .message = f.message,
            .log_excerpt = f.log_excerpt,
            .finished = f.finished,
            .frames = frames,
        };
    }
    return out;
}

/// The arguments of a tests{} or headless{} call in the guide's record.
const RunnerCall = struct {
    packages: ?[]const []const u8 = null,
    scripts: ?[]const []const u8 = null,
    names: ?[]const []const u8 = null,
};

/// A runner's report: its result table, and for the guide whether it passed and its failures.
const Ran = struct {
    table: TableId,
    ok: bool,
    failures: []const test_report.Failure = &.{},
    scripts: []const test_report.ScriptResult = &.{},
    /// False: bash did not run the command, so no parser read an output.
    parsed: bool = true,
};

/// A report's places as PATH:LINE lines (each listed failure's, then its frames; each failed
/// script's), then `text`.
fn report_places(arena: Allocator, ran: Ran, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const listed = test_report.FAILURES_SHOWN_MAX;
    for (ran.failures[0..@min(ran.failures.len, listed)]) |failure| {
        if (failure.path.len > 0 and failure.line > 0) {
            try out.print(arena, "{s}:{d}\n", .{ failure.path, failure.line });
        }
        for (failure.frames) |frame| {
            if (frame.path.len > 0 and frame.line > 0) {
                try out.print(arena, "{s}:{d}\n", .{ frame.path, frame.line });
            }
        }
    }
    for (ran.scripts[0..@min(ran.scripts.len, listed)]) |script| {
        if (!script.ok and script.script.len > 0 and script.line > 0) {
            try out.print(arena, "{s}:{d}\n", .{ script.script, script.line });
        }
    }
    try out.appendSlice(arena, text);
    return out.items;
}

/// Bash spills large results itself. Save a complete inline result in the same private folder.
fn save_test_log(c: Call, output: []const u8) Allocator.Error![]const u8 {
    const io = c.context.checks.io orelse return "";
    if (c.context.log_dir.len == 0) return "";
    var spill: @import("../harness/spill.zig").Spill = .{
        .io = io,
        .dir = c.context.log_dir,
    };
    return (try spill.write(c.ev.arena, "tests", output)) orelse "";
}

fn runner_format(kind: checks_config.Kind, runner: *const checks_config.Runner) []const u8 {
    return if (runner.format.len > 0) runner.format else switch (kind) {
        .tests => "lines",
        .headless => "headless",
    };
}

/// The result of a runner's `command` from its bash result `b` (ok, exit, state, ms, output
/// or text, spill): the counts, the failures and the report text of the runner's parser.
fn runner_report(
    c: Call,
    kind: checks_config.Kind,
    r: *const checks_config.Runner,
    command: []const u8,
    b: Value,
    items: []const []const u8,
    names: []const []const u8,
) LuaFailure!Ran {
    const ev = c.ev;
    const arena = ev.arena;
    const exit_value = try get_field(ev, b, "exit");
    const out = try new_table(ev);
    try put_text(ev, out, "kind", @tagName(kind));
    const spill = try text_of(ev, try get_field(ev, b, "spill"));
    if (kind == .tests or spill.len > 0) try put_text(ev, out, "log", spill);
    if (!value.truthy(try get_field(ev, b, "ok")) and exit_value.kind != .int) {
        // bash did not run it (a refusal, a busy shell): its text says why.
        const why = try text_of(ev, try get_field(ev, b, "text"));
        try put(ev, out, "ok", value.FALSE);
        for ([_][]const u8{ "passed", "failed", "skipped" }) |field| try put(
            ev,
            out,
            field,
            value.int_value(0),
        );
        try put(ev, out, "timed_out", value.FALSE);
        try put(ev, out, "exit_code", value.int_value(-1));
        try put(ev, out, "exit", value.int_value(-1));
        try put(ev, out, "failures", value.table_value(try new_list(ev)));
        try put(ev, out, "leaks", value.table_value(try new_list(ev)));
        try put_text(ev, out, "error", why);
        try put_text(ev, out, "text", try std.mem.concat(arena, u8, &.{ "FAIL: ", why }));
        return .{ .table = out, .ok = false, .parsed = false };
    }
    const output_value = either(try get_field(ev, b, "output"), try get_field(ev, b, "text"));
    var output = try text_of(ev, output_value);
    if (spill.len > 0) {
        const whole = try c.context.read_file(ev, spill);
        if (whole.err.len == 0 and !whole.binary) output = whole.content;
    }
    // A cut output names its spill file: with none, the text is the whole output.
    if (kind == .tests and spill.len == 0) {
        try put_text(ev, out, "log", try save_test_log(c, output));
    }
    // A stopped command has the exit of its kill, not its own.
    const killed = try text_of(ev, try get_field(ev, b, "killed"));
    const timed_out = exit_value.kind != .int or killed.len > 0;
    const exit_code: i64 = if (!timed_out) exit_value.u.i else -1;
    const format_name = runner_format(kind, r);
    if (std.mem.eql(u8, format_name, "junit") and r.report.len > 0) {
        const file = try c.context.read_file(ev, r.report);
        if (file.err.len == 0 and !file.binary) output = file.content;
    }
    var report = try lua_parsers.parse(
        arena,
        c.context.checks.parsers,
        format_name,
        output,
        .{ .io = c.context.checks.io, .outer = ev.host },
    );
    if (timed_out) report.timed_out = true;
    if (kind == .tests and report.cached > 0) {
        const cached = if (report.cached_items.len > 0) report.cached_items else items;
        try cached_check(c, r.dirs, cached, &report);
    }
    if (exit_code != 0 and report.failed == 0 and report.failures.len == 0) {
        const cause: []const u8 = if (!timed_out) "" else if (std.mem.eql(u8, killed, "timeout"))
            test_report.TIMED_OUT
        else if (std.mem.eql(u8, killed, "cancelled"))
            test_report.INTERRUPTED
        else
            last_line_of(try text_of(ev, try get_field(ev, b, "text")));
        report = try test_report.without_result(
            arena,
            report,
            kind,
            exit_code,
            cause,
            command,
            output,
        );
    }
    if (kind == .tests and std.meta.stringToEnum(test_report.Format, format_name) == .odin) {
        try runs_check(c, r.dirs, items, names, exit_code, &report);
    }
    const ok = exit_code == 0 and report.failed == 0 and report.failures.len == 0;
    try put(ev, out, "ok", bool_value(ok));
    try put(ev, out, "passed", value.int_value(report.passed));
    try put(ev, out, "failed", value.int_value(report.failed));
    try put(ev, out, "skipped", value.int_value(report.skipped));
    try put(ev, out, "cached", value.int_value(report.cached));
    try put(ev, out, "timed_out", bool_value(report.timed_out));
    try put(ev, out, "exit_code", value.int_value(exit_code));
    try put(ev, out, "exit", value.int_value(exit_code));
    // Packages that passed with no test count printed: passed=0 then is no "nothing ran".
    if (report.ok_uncounted > 0) try put(
        ev,
        out,
        "uncounted",
        value.int_value(report.ok_uncounted),
    );
    try put(ev, out, "ms", try get_field(ev, b, "ms"));
    if (report.not_ran.len > 0) try put_text(ev, out, "not_ran", report.not_ran);
    const ran = @as(i64, report.passed) - report.cached_tests + report.failed;
    try put(ev, out, "ran", value.int_value(ran));
    if (report.cached_tests > 0) try put(
        ev,
        out,
        "cached_tests",
        value.int_value(report.cached_tests),
    );
    const failures = try new_list(ev);
    const all = try arena.dupe(test_report.Failure, report.failures);
    const listed = all[0..@min(all.len, test_report.FAILURES_SHOWN_MAX)];
    try enrich(c, r.dirs, listed);
    report.failures = all;
    for (listed, 1..) |failure, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "name", failure.name);
        if (failure.pkg.len > 0) try put_text(ev, row, "pkg", failure.pkg);
        if (failure.path.len > 0) try put_text(ev, row, "path", failure.path);
        if (failure.line > 0) try put(ev, row, "line", value.int_value(failure.line));
        if (failure.message.len > 0) try put_text(
            ev,
            row,
            "message",
            utf8_cut(failure.message, EXCERPT_BYTES_MAX),
        );
        if (failure.log_excerpt.len > 0) try put_text(
            ev,
            row,
            "log_excerpt",
            utf8_cut(failure.log_excerpt, EXCERPT_BYTES_MAX),
        );
        if (failure.body.len > 0) try put_text(ev, row, "body", failure.body);
        if (failure.commit.len > 0) try put_text(ev, row, "commit", failure.commit);
        const frames = try new_list(ev);
        for (failure.frames, 1..) |frame, k| {
            const frame_row = try new_table(ev);
            try put_text(ev, frame_row, "path", frame.path);
            if (frame.line > 0) try put(ev, frame_row, "line", value.int_value(frame.line));
            if (frame.symbol.len > 0) try put_text(ev, frame_row, "symbol", frame.symbol);
            if (frame.signature.len > 0) try put_text(
                ev,
                frame_row,
                "signature",
                frame.signature,
            );
            if (frame.text.len > 0) try put_text(ev, frame_row, "text", frame.text);
            try set_at(ev, frames, @intCast(k), value.table_value(frame_row));
        }
        try put(ev, row, "frames", value.table_value(frames));
        try set_at(ev, failures, @intCast(i), value.table_value(row));
    }
    if (kind == .headless) try put(
        ev,
        out,
        "results",
        value.table_value(try script_rows(c, report.scripts)),
    );
    try put(ev, out, "failures", value.table_value(failures));
    const leaks = try new_list(ev);
    for (report.leaks[0..@min(report.leaks.len, test_report.FAILURES_SHOWN_MAX)], 1..) |leak, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "name", leak.name);
        try put_text(ev, row, "pkg", leak.pkg);
        try put_text(ev, row, "path", leak.path);
        try put(ev, row, "line", value.int_value(leak.line));
        try put_text(ev, row, "kind", @tagName(leak.kind));
        try put(
            ev,
            row,
            "bytes",
            value.int_value(@intCast(@min(leak.bytes, std.math.maxInt(i64)))),
        );
        try set_at(ev, leaks, @intCast(i), value.table_value(row));
    }
    try put(ev, out, "leaks", value.table_value(leaks));
    if (timed_out) try put_text(ev, out, "error", try text_of(ev, try get_field(ev, b, "text")));
    var summary_text = try test_report.report_text(
        arena,
        report,
        ok,
        kind,
        exit_code,
        test_report.FAILURES_SHOWN_MAX,
    );
    if (!ok) {
        if (c.context.checks.io) |io| {
            summary_text = try test_report.attach_snippets(
                arena,
                io,
                c.context.root,
                summary_text,
                report,
                test_report.FAILURES_SHOWN_MAX,
            );
        }
    }
    try put_text(ev, out, "text", summary_text);
    return .{ .table = out, .ok = ok, .failures = report.failures, .scripts = report.scripts };
}

/// What a tests{} run of the odin format ran, from what it asked for (test_context.zig).
fn runs_check(
    c: Call,
    dirs: []const []const u8,
    items: []const []const u8,
    names: []const []const u8,
    exit_code: i64,
    report: *test_report.Report,
) Allocator.Error!void {
    const root = std.mem.trimEnd(u8, c.context.root, "/");
    const io = c.context.checks.io;
    try test_context.runs_check(c.ev.arena, io, root, dirs, items, names, exit_code, report);
}

/// A cached pass is the runner's result for the files as they were when it passed. The
/// project's check of the cached packages' dirs tells whether the current code still compiles:
/// each error is a "build" failure, so a stale cache entry never reads as a pass.
fn cached_check(
    c: Call,
    dirs: []const []const u8,
    names: []const []const u8,
    report: *test_report.Report,
) LuaFailure!void {
    const ev = c.ev;
    const arena = ev.arena;
    const io = c.context.checks.io orelse return;
    const root = std.mem.trimEnd(u8, c.context.root, "/");
    if (root.len == 0 or !c.has_tool("check")) return;
    const cached = try test_context.cached_dirs(arena, io, root, dirs, names);
    if (cached.paths.len == 0) return;
    const list = try new_list(ev);
    for (cached.paths, 1..) |dir, i| {
        try set_at(ev, list, @intCast(i), try value.str_copy(&ev.o, arena, dir));
    }
    const args = try paths_table(ev, value.table_value(list));
    const r = try c.call_tool_with("check", args, .structured);
    const text = try text_of(ev, try get_field(ev, r, "text"));
    try test_context.cached_failures(arena, root, cached, text, report);
}

/// The project side of the listed failures (test_context.zig), and the last commit of each
/// top frame's file. Nothing without a root.
fn enrich(c: Call, dirs: []const []const u8, listed: []test_report.Failure) LuaFailure!void {
    const arena = c.ev.arena;
    const io = c.context.checks.io orelse return;
    const root = std.mem.trimEnd(u8, c.context.root, "/");
    if (root.len == 0) return;
    try test_context.enrich(arena, io, root, root, dirs, &.{}, c.context.git_finder, listed);
    var commits: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (listed) |*failure| {
        if (failure.frames.len == 0) continue;
        const path = failure.frames[0].path;
        if (commits.get(path)) |commit| {
            failure.commit = commit;
        } else if (commits.count() < test_context.COMMITS_MAX) {
            failure.commit = try last_commit(c, path);
            try commits.put(arena, path, failure.commit);
        }
    }
}

/// "abc1234 subject": the last commit of the project file `path`; "": none, or git failed.
fn last_commit(c: Call, path: []const u8) LuaFailure![]const u8 {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return "";
    const ev = c.ev;
    const args = try new_table(ev);
    const quoted = try checks_config.shell_quote(ev.arena, path);
    const command = try ev.arena.print("git log -1 --format='%h %s' -- {s}", .{quoted});
    try put_text(ev, args, "command", command);
    const r = try c.call_tool_with("bash", value.table_value(args), .git_query);
    if (!value.truthy(try get_field(ev, r, "ok"))) return "";
    const output = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    if (output.kind != .string) return "";
    return std.mem.trim(u8, try text_of(ev, output), " \t\r\n");
}

/// The rows of a headless run's scripts. A failed one with a line also gets that line of the
/// script (`expected`) and the last `shot FILE` at or before it (`screenshot`).
fn script_rows(c: Call, scripts: []const test_report.ScriptResult) LuaFailure!TableId {
    const ev = c.ev;
    const rows = try new_list(ev);
    for (scripts[0..@min(scripts.len, test_report.FAILURES_SHOWN_MAX)], 1..) |script, i| {
        var expected: []const u8 = "";
        var screenshot: []const u8 = "";
        if (!script.ok and script.line > 0) {
            const file = try c.context.read_file(ev, script.script);
            if (file.err.len == 0 and !file.binary) {
                var lines = std.mem.splitScalar(u8, file.content, '\n');
                var n: u32 = 0;
                while (lines.next()) |l| {
                    n += 1;
                    const t = std.mem.trim(u8, l, " \t\r");
                    if (std.mem.startsWith(u8, t, "shot ")) {
                        var words = std.mem.tokenizeAny(u8, t, " \t");
                        _ = words.next();
                        if (words.next()) |shot| screenshot = shot;
                    }
                    if (n == script.line) {
                        expected = t;
                        break;
                    }
                }
            }
        }
        const row = try new_table(ev);
        try put_text(ev, row, "script", script.script);
        try put(ev, row, "ok", bool_value(script.ok));
        try put_text(ev, row, "step", script.step);
        try put(ev, row, "line", value.int_value(script.line));
        try put_text(ev, row, "expected", expected);
        try put_text(ev, row, "got", utf8_cut(script.got, EXCERPT_BYTES_MAX));
        try put_text(ev, row, "screenshot", screenshot);
        try set_at(ev, rows, @intCast(i), value.table_value(row));
    }
    return rows;
}

fn bool_value(b: bool) Value {
    return if (b) value.TRUE else value.FALSE;
}

/// The last line of a text that is not blank; "" when none.
fn last_line_of(text: []const u8) []const u8 {
    var rest = std.mem.trimEnd(u8, text, " \t\r\n");
    if (std.mem.findScalarLast(u8, rest, '\n')) |nl| rest = rest[nl + 1 ..];
    return std.mem.trim(u8, rest, " \t\r");
}

/// At most `max` bytes of `s`, cut before a UTF-8 continuation byte.
fn utf8_cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// "40 ms" under a second, else "1.2 s"; "?" when the value is no number.
fn ms_text(arena: Allocator, ms: Value) Allocator.Error![]const u8 {
    const n: f64 = switch (ms.kind) {
        .int => @floatFromInt(ms.u.i),
        .float => ms.u.f,
        else => return "?",
    };
    if (n < std.time.ms_per_s) {
        if (ms.kind == .int) return arena.print("{d} ms", .{ms.u.i});
        return arena.print("{d} ms", .{n});
    }
    return arena.print("{d:.1} s", .{n / std.time.ms_per_s});
}

/// gate{seconds?, wait?, job?}: the gate list of the test_run runners as one background job.
/// The result is steps{} data once the job ended, else the job id, the steps so far and how to
/// wait again.
fn lua_gate(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = lib.arg(args, 0);
    const t = if (given.kind == .nil) try new_table(ev) else try c.named(given);
    // A false seconds or wait is no value, as `a.seconds or 600` takes it.
    const seconds = truthy_or_nil(get(ev, t, "seconds"));
    const wait = either(get(ev, t, "wait"), value.int_value(GATE_WAIT_SECONDS));
    const runners_args = try new_table(ev);
    try put_text(ev, runners_args, "action", "runners");
    const runners = try test_run_must(c, runners_args, "local 'runners'");
    // The calls of this gate call, for the guide's record: test_run runners first.
    var calls: u32 = 1;
    const list = try gate_list(c, runners, seconds);
    if (list.len == 0) return c.fail(NO_GATE);
    const job = get(ev, t, "job");
    if (value.truthy(job)) return gate_job(c, job, wait, list, calls);
    var limit: f64 = 0;
    for (list) |*s| {
        if (s.runner) |kind| {
            const command_args = try new_table(ev);
            try put_text(ev, command_args, "action", "command");
            try put_text(ev, command_args, "kind", @tagName(kind));
            try put(ev, command_args, "seconds", seconds);
            const spec = try test_run_must(c, command_args, "local 'spec'");
            calls += 1;
            s.command = try tostring(ev, get(ev, spec, "command"));
            const log = get(ev, spec, "log");
            if (value.truthy(log)) s.log = try tostring(ev, log);
            const timeout = either(get(ev, spec, "timeout"), value.int_value(GATE_STEP_SECONDS));
            limit += number_of(value.to_number(&ev.o, timeout) orelse NIL) orelse return eval.throw(
                ev,
                "attempt to perform arithmetic on a non-number value (field 'timeout')",
            );
        } else {
            limit += number_of(value.to_number(&ev.o, s.seconds) orelse NIL) orelse
                return eval.throw(
                    ev,
                    "attempt to perform arithmetic on a non-number value (field 'seconds')",
                );
        }
    }
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", try gate_script(ev.arena, list));
    try put(ev, bash_args, "background", value.TRUE);
    try put(ev, bash_args, "timeout", num_value(limit));
    const b = try c.call_tool("bash", value.table_value(bash_args), true);
    calls += 1;
    const id = try get_field(ev, b, "job");
    if (!value.truthy(id)) return c.failf(
        "gate: the background job did not start: {s}",
        .{try text_of(ev, try get_field(ev, b, "text"))},
    );
    return gate_job(c, id, wait, list, calls);
}

/// A test_run call that must succeed: its failure is the script's tool error. The result: its
/// JSON text decoded, a table (`what` names the value when it is not one).
fn test_run_must(c: Call, args: TableId, what: []const u8) LuaFailure!TableId {
    const ev = c.ev;
    const r = try c.call_tool_with("test_run", value.table_value(args), .structured);
    if (!value.truthy(try get_field(ev, r, "ok"))) {
        const why = try text_of(ev, try get_field(ev, r, "text"));
        return c.context.tool_error(ev, .test_run_call, why);
    }
    const v = try json.decode(ev, try get_field(ev, r, "text"));
    if (!is_table(ev, v)) return index_error(c, v, what);
    return v.u.t;
}

/// gate's error when wait is no number: the job polls with math.min(wait, 120).
fn wait_error(c: Call, wait: Value) LuaFailure![]const Value {
    return eval.throw(c.ev, try c.ev.arena.print(
        "bad argument #1 to 'min' (number expected, got {s})",
        .{value.type_name(wait)},
    ));
}

/// The value, or nil when it is false.
fn truthy_or_nil(v: Value) Value {
    return if (value.truthy(v)) v else NIL;
}

/// A gate command that is not a runner (a build): longer than bash's default.
const GATE_STEP_SECONDS: i64 = 600;
/// gate{} waits this long for its job by default: a script's run stops at 300 s.
const GATE_WAIT_SECONDS: i64 = 150;
/// The longest wait of one bash{job=, wait=} call of gate.
const GATE_BG_WAIT_MAX: f64 = 120;
/// The mark of gate's background script and of its step lines.
pub const GATE_MARK = "@@ymir-gate";
/// "-end <step> <exit> <seconds>".
const GATE_END_FIELDS = 3;
/// " <step> <kind> <log>", then the name.
const GATE_START_FIELDS = 3;
/// The kind word of a start line for a step that is no runner.
const GATE_COMMAND = "command";
/// The log word of a start line for a step with no log.
const GATE_NO_LOG = "-";
const NO_GATE = "gate: the project has no \"gate\" in .ymir/checks.json, e.g. " ++
    "{\"gate\": [\"make\", \"tests\", \"headless\"]} (a runner id or a command each); " ++
    "steps{{name, command}, ...} runs any chain";

const GateStep = struct {
    name: []const u8,
    command: []const u8,
    /// The runner of the step; null: a shell command.
    runner: ?checks_config.Kind,
    /// A command step's seconds (seconds= or GATE_STEP_SECONDS).
    seconds: Value,
    /// A runner step's log from test_run command; null: none.
    log: ?[]const u8 = null,
};

/// A number value as f64, or null.
fn number_of(v: Value) ?f64 {
    return switch (v.kind) {
        .int => @floatFromInt(v.u.i),
        .float => if (std.math.isFinite(v.u.f)) v.u.f else null,
        else => null,
    };
}

/// An int value when x is whole, else a float value.
fn num_value(x: f64) Value {
    if (@floor(x) == x and @abs(x) < 9.0e15) return value.int_value(@intFromFloat(x));
    return value.float_value(x);
}

/// The steps of the gate list of the test_run runners JSON: a runner id runs that runner's
/// command, another entry is a shell command named by its program (or a shell's script).
fn gate_list(c: Call, runners: TableId, seconds: Value) LuaFailure![]GateStep {
    const ev = c.ev;
    const gl = get(ev, runners, "gate");
    const count = if (is_table(ev, gl)) value.raw_len(&ev.o, gl.u.t) else 0;
    var list: std.ArrayList(GateStep) = .empty;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const g = at(ev, gl.u.t, i);
        const g_text = if (g.kind == .string) value.as_str(&ev.o, g) else "";
        if (std.meta.stringToEnum(checks_config.Kind, g_text)) |kind| {
            const r = get(ev, runners, g_text);
            if (!value.truthy(r)) return c.failf(
                "gate: the gate names the {s} runner, but .ymir/checks.json has no runner " ++
                    "with id {s}",
                .{ g_text, g_text },
            );
            try list.append(ev.arena, .{
                .name = g_text,
                .command = try tostring(ev, r),
                .runner = kind,
                .seconds = NIL,
            });
            continue;
        }
        if (g.kind != .string) return index_error(c, g, "local 'g'");
        var words = std.mem.tokenizeAny(u8, g_text, &std.ascii.whitespace);
        var name = gate_name(words.next() orelse g_text);
        if (std.mem.eql(u8, name, "sh") or std.mem.eql(u8, name, "bash")) {
            if (words.next()) |script| name = gate_name(script);
        }
        try list.append(ev.arena, .{
            .name = name,
            .command = g_text,
            .runner = null,
            .seconds = either(seconds, value.int_value(GATE_STEP_SECONDS)),
        });
    }
    return list.items;
}

/// A gate command's step name: its program with no directory and no extension.
fn gate_name(word: []const u8) []const u8 {
    var base = word;
    if (std.mem.findScalarLast(u8, word, '/')) |slash| {
        if (slash + 1 < word.len) base = word[slash + 1 ..];
    }
    if (std.mem.findScalarLast(u8, base, '.')) |dot| {
        if (dot + 1 < base.len) {
            for (base[dot + 1 ..]) |ch| {
                if (!std.ascii.isAlphanumeric(ch)) break;
            } else base = base[0..dot];
        }
    }
    return base;
}

/// The job's script: per step a start line (step, kind, log, name), the step, an end line; it
/// stops at a failure. A runner step runs test_run's command, which writes its log and LOG.rc;
/// a runner whose exit file is missing ends with 127.
fn gate_script(arena: Allocator, list: []const GateStep) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list, 1..) |s, n| {
        if (n > 1) try out.append(arena, '\n');
        const kind = if (s.runner) |runner| @tagName(runner) else GATE_COMMAND;
        const mark = try arena.print("{s} {d} {s} {s} {s}", .{
            GATE_MARK, n, kind, s.log orelse GATE_NO_LOG, s.name,
        });
        try out.print(arena, "echo {s}; t=$SECONDS\n", .{try quote(arena, mark)});
        if (s.log) |log| {
            const rc = try quote(arena, try std.mem.concat(arena, u8, &.{ log, ".rc" }));
            try out.print(
                arena,
                "{s}\nrc=$(cat {s} 2>/dev/null || echo 127)\n",
                .{ s.command, rc },
            );
        } else {
            try out.print(arena, "(\n{s}\n)\nrc=$?\n", .{s.command});
        }
        try out.print(
            arena,
            "echo; echo \"{s}-end {d} $rc $((SECONDS-t))\"; [ \"$rc\" = 0 ] || exit \"$rc\"",
            .{ GATE_MARK, n },
        );
    }
    return out.items;
}

/// The `state` words of a bash job that gate reads.
const RunState = enum { running, ended, timeout };

fn run_state(text: []const u8) ?RunState {
    return std.meta.stringToEnum(RunState, text);
}

/// gate{job=ID, wait=N}: the job's state now (waiting up to N s, in calls of at most
/// GATE_BG_WAIT_MAX s); the steps{} result once it ended, else the steps so far. `calls`: the
/// calls this gate call made before.
fn gate_job(
    c: Call,
    id: Value,
    wait_value: Value,
    list: []const GateStep,
    calls_before: u32,
) LuaFailure![]const Value {
    const ev = c.ev;
    const wait = number_of(value.to_number(&ev.o, wait_value) orelse NIL) orelse
        return wait_error(c, wait_value);
    var left = wait;
    var b = try gate_poll(c, id, left);
    left -= GATE_BG_WAIT_MAX;
    var calls: u32 = calls_before + 1;
    while (run_state(try text_of(ev, try get_field(ev, b, "state"))) == .running and left > 0) {
        b = try gate_poll(c, id, left);
        left -= GATE_BG_WAIT_MAX;
        calls += 1;
    }
    const state_value = try get_field(ev, b, "state");
    const state = if (state_value.kind == .string) value.as_str(&ev.o, state_value) else "";
    const spill = try get_field(ev, b, "spill");
    const output = try gate_output(c, spill);
    const rows = try new_list(ev);
    const count = try gate_rows(c, rows, output, spill, state, list, &calls);
    var failed: ?[]const u8 = null;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const row = at(ev, rows, i).u.t;
        if (failed == null and !value.truthy(get(ev, row, "ok")) and !value.truthy(
            get(ev, row, "running"),
        )) failed = try text_of(ev, get(ev, row, "name"));
    }
    const id_text = try tostring(ev, id);
    const out = try new_table(ev);
    try put(ev, out, "job", id);
    try put(ev, out, "state", state_value);
    try put(ev, out, "steps", value.table_value(rows));
    const not_run = try new_list(ev);
    try put(ev, out, "not_run", value.table_value(not_run));
    if (run_state(state) == .running) {
        var text: std.ArrayList(u8) = .empty;
        try text.print(
            ev.arena,
            "gate: running (job {s}, {s}; {d} of {d} steps started",
            .{ id_text, try ms_text(ev.arena, try get_field(ev, b, "ms")), count, list.len },
        );
        if (count > 0) try text.print(
            ev.arena,
            ", now {s}",
            .{try tostring(ev, get(ev, at(ev, rows, count).u.t, "name"))},
        );
        try text.append(ev.arena, ')');
        i = 1;
        while (i <= count) : (i += 1) {
            const row = at(ev, rows, i).u.t;
            if (value.truthy(get(ev, row, "running"))) continue;
            try text.print(
                ev.arena,
                "\n{s} {s} · exit {s} · {s}",
                .{
                    try tostring(ev, get(ev, row, "name")),
                    if (value.truthy(get(ev, row, "ok"))) "ok" else "FAIL",
                    try tostring(ev, get(ev, row, "exit")),
                    try ms_text(ev.arena, get(ev, row, "ms")),
                },
            );
        }
        const q = if (id.kind == .string) try ev.arena.print("\"{s}\"", .{id_text}) else id_text;
        try text.print(
            ev.arena,
            "\ngate{{job={s}}} waits for it again (wait=N, {d} s by default); bash{{job={s}, " ++
                "kill=true}} stops it",
            .{ q, GATE_WAIT_SECONDS, q },
        );
        if (failed) |name| try put_text(ev, out, "failed", name);
        try put_text(ev, out, "text", text.items);
        // A job still running verifies nothing yet.
        if (c.context.amend) |amend| try amend(
            ev,
            calls,
            "gate",
            "{\"running\":true}",
            text.items,
            false,
        );
        return lib.ret1(ev, text_result(ev, out));
    }
    const ended = run_state(state) == .ended;
    if (!ended and failed == null) {
        failed = if (count > 0) try tostring(
            ev,
            get(ev, at(ev, rows, count).u.t, "name"),
        ) else "gate";
    }
    const exit_number = number_of(try get_field(ev, b, "exit"));
    const ok = ended and exit_number != null and exit_number.? == 0 and failed == null;
    var not_run_names: std.ArrayList([]const u8) = .empty;
    for (list) |s| {
        var seen = false;
        i = 1;
        while (i <= count and !seen) : (i += 1) seen = std.mem.eql(
            u8,
            try tostring(ev, get(ev, at(ev, rows, i).u.t, "name")),
            s.name,
        );
        if (seen) continue;
        try not_run_names.append(ev.arena, s.name);
        try set_at(
            ev,
            not_run,
            @intCast(not_run_names.items.len),
            try value.str_copy(&ev.o, ev.arena, s.name),
        );
    }
    var text = try steps_text(ev, "gate", ok, failed, rows, count, not_run_names.items, list.len);
    if (!ended) {
        const nl = std.mem.findScalar(u8, text, '\n') orelse text.len;
        text = try ev.arena.print(
            "{s}\nthe job {s}: {s}{s}",
            .{ text[0..nl], id_text, try tostring(ev, state_value), text[nl..] },
        );
    }
    try put(ev, out, "ok", bool_value(ok));
    if (failed) |name| try put_text(ev, out, "failed", name);
    try put_text(ev, out, "text", text);
    if (c.context.amend) |amend| try amend(ev, calls, "gate", "{}", text, !ok);
    return lib.ret1(ev, text_result(ev, out));
}

/// One bash{job=, wait=} call of gate: at most GATE_BG_WAIT_MAX s.
fn gate_poll(c: Call, id: Value, left: f64) LuaFailure!Value {
    const bash_args = try new_table(c.ev);
    try put(c.ev, bash_args, "job", id);
    try put(c.ev, bash_args, "wait", num_value(@min(left, GATE_BG_WAIT_MAX)));
    return c.call_tool("bash", value.table_value(bash_args), true);
}

/// The job's whole output as lines(spill) reads it: a text with a newline is its own lines,
/// else the file at that path.
fn gate_output(c: Call, spill: Value) LuaFailure![]const u8 {
    const ev = c.ev;
    const path = if (spill.kind == .string) value.as_str(&ev.o, spill) else "";
    if (path.len == 0) return c.fail("lines: a path string is required");
    if (std.mem.findScalar(u8, path, '\n') != null) return path;
    if (std.mem.startsWith(u8, path, "[exit ")) return c.failf(
        "read_all({s}): this is the last line of a tools.bash result (its exit and time), not " ++
            "a path: skip lines that start with \"[exit \"",
        .{path},
    );
    const whole = try c.context.read_file(ev, path);
    if (whole.err.len > 0) return c.failf("lines({s}): {s}", .{ path, whole.err });
    return whole.content;
}

/// The step that a start line opened.
const GateCur = struct {
    kind: []const u8,
    log: []const u8,
    name: []const u8,
    command: []const u8,
};

/// The job's output as steps{} rows in `rows`: each started step with its output (its tail; a
/// runner's report from test_run parse of its log), its exit and seconds; a step with no end
/// line is the one running (state) or the one stopped. Returns the count of rows.
fn gate_rows(
    c: Call,
    rows: TableId,
    output: []const u8,
    spill: Value,
    state: []const u8,
    list: []const GateStep,
    calls: *u32,
) LuaFailure!i64 {
    const ev = c.ev;
    var count: i64 = 0;
    var cur: ?GateCur = null;
    var buf: std.ArrayList([]const u8) = .empty;
    var it: LineIter = .{ .s = output };
    while (it.next()) |line| {
        const mark = std.mem.find(u8, line, GATE_MARK);
        const before = if (mark) |m| line[0..m] else line;
        if (cur != null and (mark == null or before.len > 0)) try buf.append(ev.arena, before);
        const m = mark orelse continue;
        const rest = line[m + GATE_MARK.len ..];
        const end_mark = "-end ";
        const end = if (std.mem.startsWith(u8, rest, end_mark))
            gate_end(rest[end_mark.len..])
        else
            null;
        if (end != null and cur != null) {
            // the echo before the end line
            if (buf.items.len > 0 and buf.items[buf.items.len - 1].len == 0) _ = buf.pop();
            count += 1;
            const row = try gate_row(c, cur.?, buf.items, spill, state, end, calls);
            try set_at(ev, rows, count, value.table_value(row));
            cur = null;
            buf.clearRetainingCapacity();
            continue;
        }
        const start = gate_start(rest) orelse
            return eval.throw(ev, "bad argument #1 to 'tonumber' (value expected)");
        const n = start.n;
        const command = if (n >= 1 and n <= list.len) list[n - 1].command else "";
        cur = .{ .kind = start.kind, .log = start.log, .name = start.name, .command = command };
    }
    if (cur) |s| {
        count += 1;
        const row = try gate_row(c, s, buf.items, spill, state, null, calls);
        try set_at(ev, rows, count, value.table_value(row));
    }
    return count;
}

const GateEnd = struct { rc: i64, seconds: i64 };

/// "<step> <exit> <seconds>" of an end line, or null.
fn gate_end(s: []const u8) ?GateEnd {
    var fields: [GATE_END_FIELDS][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, s, ' ');
    for (&fields) |*x| x.* = it.next() orelse return null;
    if (it.next() != null) return null;
    _ = std.fmt.parseUnsigned(u32, fields[0], 10) catch return null;
    if (fields[1].len == 0 or fields[1][0] == '+') return null;
    return .{
        .rc = std.fmt.parseInt(i64, fields[1], 10) catch return null,
        .seconds = std.fmt.parseUnsigned(u32, fields[2], 10) catch return null,
    };
}

const GateStart = struct { n: usize, kind: []const u8, log: []const u8, name: []const u8 };

/// " <step> <kind> <log> <name>" of a start line, or null.
fn gate_start(s: []const u8) ?GateStart {
    if (!std.mem.startsWith(u8, s, " ")) return null;
    var w = s[1..];
    var parts: [GATE_START_FIELDS][]const u8 = undefined;
    for (&parts) |*part| {
        const j = std.mem.findAny(u8, w, &std.ascii.whitespace) orelse return null;
        if (j == 0 or w[j] != ' ') return null;
        part.* = w[0..j];
        w = w[j + 1 ..];
    }
    for (parts[0]) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    return .{
        .n = std.fmt.parseUnsigned(usize, parts[0], 10) catch return null,
        .kind = parts[1],
        .log = parts[2],
        .name = w,
    };
}

/// One gate row. A runner step that ended and has a log gets its report from test_run parse;
/// the kind and log words come from the job output, and test_run refuses a log that is not one
/// of its own.
fn gate_row(
    c: Call,
    s: GateCur,
    lines_of_step: []const []const u8,
    spill: Value,
    state: []const u8,
    end: ?GateEnd,
    calls: *u32,
) LuaFailure!TableId {
    const ev = c.ev;
    const text = try std.mem.join(ev.arena, "\n", lines_of_step);
    // The kind word is any word of the job output: a runner id or GATE_COMMAND.
    const is_command = std.mem.eql(u8, s.kind, GATE_COMMAND);
    const row = try new_table(ev);
    try put_text(ev, row, "name", s.name);
    try put_text(ev, row, "command", if (is_command) s.command else s.kind);
    try put(ev, row, "ok", bool_value(end != null and end.?.rc == 0));
    try put(ev, row, "exit", value.int_value(if (end) |e| e.rc else -1));
    if (end) |e| try put(ev, row, "ms", value.int_value(e.seconds * std.time.ms_per_s));
    try put(ev, row, "timed_out", bool_value(end == null and run_state(state) == .timeout));
    try put(ev, row, "spill", spill);
    try put_text(ev, row, "tail", try last_lines(ev.arena, text, STEP_TAIL_LINES));
    if (end == null and run_state(state) == .running) try put(ev, row, "running", value.TRUE);
    if (is_command or std.mem.eql(u8, s.log, GATE_NO_LOG) or end == null) return row;
    const parse_args = try new_table(ev);
    try put_text(ev, parse_args, "action", "parse");
    try put_text(ev, parse_args, "kind", s.kind);
    try put_text(ev, parse_args, "log", s.log);
    const p = try c.call_tool_with("test_run", value.table_value(parse_args), .structured);
    calls.* += 1;
    try put_text(ev, row, "runner", s.kind);
    if (!value.truthy(try get_field(ev, p, "ok"))) {
        try put(ev, row, "ok", value.FALSE);
        try put_text(ev, row, "error", try text_of(ev, try get_field(ev, p, "text")));
        return row;
    }
    const t = try json.decode(ev, try get_field(ev, p, "text"));
    if (!is_table(ev, t)) return index_error(c, t, "local 't'");
    const FIELDS = [_][2][]const u8{
        .{ "ok", "ok" },
        .{ "exit", "exit_code" },
        .{ "failures", "failures" },
        .{ "leaks", "leaks" },
        .{ "results", "results" },
        .{ "spill", "log" },
        .{ "text", "text" },
        .{ "error", "error" },
    };
    for (FIELDS) |pair| try put(ev, row, pair[0], get(ev, t.u.t, pair[1]));
    const report_text = try text_of(ev, get(ev, t.u.t, "text"));
    try put_text(ev, row, "tail", try last_lines(ev.arena, report_text, STEP_TAIL_LINES));
    return row;
}

/// The text of a steps{} or gate{} result: a head line, a line per row (a failed one with its
/// detail), then the steps not run. `failed` null: every step passed.
fn steps_text(
    ev: *Eval,
    who: []const u8,
    ok_all: bool,
    failed: ?[]const u8,
    rows: TableId,
    count: i64,
    not_run: []const []const u8,
    total: usize,
) LuaFailure![]const u8 {
    var lines: std.ArrayList(u8) = .empty;
    if (!ok_all) {
        try lines.print(
            ev.arena,
            "{s}: FAIL at {s} ({d} of {d} steps ran)",
            .{ who, failed orelse "nil", count, total },
        );
    } else {
        try lines.print(ev.arena, "{s}: ok ({d} steps)", .{ who, count });
    }
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const row = at(ev, rows, i).u.t;
        const ok = value.truthy(get(ev, row, "ok"));
        try lines.print(
            ev.arena,
            "\n{s} {s} · exit {s} · {s}",
            .{
                try tostring(ev, get(ev, row, "name")),
                if (ok) "ok" else "FAIL",
                try tostring(ev, get(ev, row, "exit")),
                try ms_text(ev.arena, get(ev, row, "ms")),
            },
        );
        if (ok) continue;
        const runner = get(ev, row, "runner").kind != .nil;
        const text = get(ev, row, "text");
        const detail = if (runner and text.kind == .string) try text_of(
            ev,
            text,
        ) else try last_lines(ev.arena, try text_of(ev, get(ev, row, "tail")), STEP_DETAIL_LINES);
        var it: LineIter = .{ .s = detail };
        while (it.next()) |line| try lines.print(ev.arena, "\n  {s}", .{line});
        const spill = get(ev, row, "spill");
        if (!runner and spill.kind == .string) try lines.print(
            ev.arena,
            "\n  whole output: {s} (lines(path) reads it)",
            .{try text_of(ev, spill)},
        );
        const note = get(ev, row, "note");
        if (note.kind == .string) try lines.print(ev.arena, "\n  {s}", .{try text_of(ev, note)});
    }
    for (not_run) |name| try lines.print(ev.arena, "\n{s} not run", .{name});
    return lines.items;
}

/// The first word of a command, or null.
fn first_word(s: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, s, &std.ascii.whitespace);
    return it.next();
}

const Step = struct { name: []const u8, command: []const u8, seconds: Value };

/// One step of steps: "command", {name, command}, {command} or {name=, command=, run= or cmd=}.
fn step_of(ev: *Eval, s: Value) Allocator.Error!?Step {
    if (s.kind == .string) {
        const command = try text_of(ev, s);
        return .{
            .name = first_word(command) orelse return null,
            .command = command,
            .seconds = NIL,
        };
    }
    if (!is_table(ev, s)) return null;
    const t = s.u.t;
    var name = either(get(ev, t, "name"), at(ev, t, 1));
    // The reference order: command, run, cmd, then the second value.
    const named = either(either(get(ev, t, "command"), get(ev, t, "run")), get(ev, t, "cmd"));
    var command = either(named, at(ev, t, 2));
    var command_text = try text_of(ev, command);
    var name_text = try text_of(ev, name);
    if (command.kind == .nil and at(ev, t, 2).kind == .nil and at(ev, t, 1).kind == .string) {
        command = at(ev, t, 1);
        command_text = try text_of(ev, command);
        const word = first_word(command_text);
        name = if (word != null) command else NIL;
        name_text = word orelse "";
    }
    if (name.kind != .string or command.kind != .string) return null;
    return .{ .name = name_text, .command = command_text, .seconds = get(ev, t, "seconds") };
}

/// The test_run runners JSON (each runner's bare command and the gate list); a failed call or
/// no test_run tool gives nil: no step is a runner.
fn test_run_runners(c: Call) LuaFailure!Value {
    const ev = c.ev;
    if (get(ev, c.context.tools, "test_run").kind == .nil) return NIL;
    const args = try new_table(ev);
    try put_text(ev, args, "action", "runners");
    const r = try c.call_tool_with("test_run", value.table_value(args), .structured);
    if (!value.truthy(try get_field(ev, r, "ok"))) return NIL;
    return json.decode(ev, try get_field(ev, r, "text"));
}

const StepRunner = struct { kind: checks_config.Kind, items: []const []const u8 };

/// The runner kind and items when `command` is the bare command of a runner in `runners` (the
/// test_run runners JSON), maybe followed by plain items: no flag, no shell.
fn step_runner_of(ev: *Eval, runners: Value, command: []const u8) LuaFailure!?StepRunner {
    if (!is_table(ev, runners)) return null;
    for ([_]checks_config.Kind{ .tests, .headless }) |kind| {
        const base_value = get(ev, runners.u.t, @tagName(kind));
        if (base_value.kind != .string) continue;
        const base = value.as_str(&ev.o, base_value);
        if (base.len == 0 or !std.mem.startsWith(u8, command, base)) continue;
        if (command.len > base.len and command[base.len] != ' ') continue;
        var items: std.ArrayList([]const u8) = .empty;
        // The words of a command: fewer than its bytes.
        var words = std.mem.tokenizeAny(u8, command[base.len..], &std.ascii.whitespace);
        while (words.next()) |word| {
            if (word[0] == '-') return null;
            for (word) |ch| {
                if (std.ascii.isAlphanumeric(ch)) continue;
                if (std.mem.findScalar(u8, "_./,:+-", ch) == null) return null;
            }
            try items.append(ev.arena, word);
        }
        return .{ .kind = kind, .items = items.items };
    }
    return null;
}

const STEPS_WAIT_SECONDS: i64 = 270;
const STEPS_PLAN_MARK = "@@ymir-steps-plan";

const StepsField = enum {
    seconds,
    check,
    fmt,
    tests,
    filters,
    names,
    packages,
    base,
    dir,
    env,
    keep_going,
    wait,
    job,
};

/// Whole seconds ("41 s") at >= 1 s, else milliseconds ("40 ms"), or "" when not a number.
fn step_time_text(arena: Allocator, ms: Value) Allocator.Error![]const u8 {
    const n: f64 = switch (ms.kind) {
        .int => @floatFromInt(ms.u.i),
        .float => if (std.math.isFinite(ms.u.f)) ms.u.f else return "",
        else => return "",
    };
    if (n < std.time.ms_per_s) {
        if (ms.kind == .int) return arena.print("{d} ms", .{ms.u.i});
        return arena.print("{d} ms", .{@as(i64, @intFromFloat(@round(n)))});
    }
    const secs: i64 = @intFromFloat(@round(n / std.time.ms_per_s));
    return arena.print("{d} s", .{secs});
}

fn step_ms_int(ms: Value) i64 {
    return switch (ms.kind) {
        .int => ms.u.i,
        .float => if (std.math.isFinite(ms.u.f)) @intFromFloat(@round(ms.u.f)) else 0,
        else => 0,
    };
}

/// Compact steps{} result text:
/// - Passed step: `name ok 41 s` (one line; no command or tail)
/// - Failed step: `name FAILED exit 1, 212 s; log PATH` plus indented failure lines
/// - `not run: a, b` only when non-empty
/// - `disk N GiB free` only below build_gate.WARN_BYTES_DEFAULT (16 GiB)
fn steps_compact_text(
    ev: *Eval,
    c: Call,
    rows: TableId,
    count: i64,
    not_run: []const []const u8,
) LuaFailure![]const u8 {
    var lines: std.ArrayList(u8) = .empty;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        if (i > 1) try lines.append(ev.arena, '\n');
        const row = at(ev, rows, i).u.t;
        const ok = value.truthy(get(ev, row, "ok"));
        const name = try tostring(ev, get(ev, row, "name"));
        const t_str = try step_time_text(ev.arena, get(ev, row, "ms"));
        if (ok) {
            if (t_str.len > 0) {
                try lines.print(ev.arena, "{s} ok {s}", .{ name, t_str });
            } else {
                try lines.print(ev.arena, "{s} ok", .{name});
            }
            continue;
        }
        try lines.print(
            ev.arena,
            "{s} FAILED exit {s}",
            .{ name, try tostring(ev, get(ev, row, "exit")) },
        );
        if (t_str.len > 0) try lines.print(ev.arena, ", {s}", .{t_str});
        const log_v = either(get(ev, row, "log"), get(ev, row, "spill"));
        if (log_v.kind == .string) {
            const log_s = value.as_str(&ev.o, log_v);
            if (log_s.len > 0 and std.mem.findScalar(u8, log_s, '\n') == null) {
                try lines.print(ev.arena, "; log {s}", .{log_s});
            }
        }
        const flines = get(ev, row, "failure_lines");
        var wrote_detail = false;
        if (is_table(ev, flines)) {
            const n = value.raw_len(&ev.o, flines.u.t);
            var idx: i64 = 1;
            while (idx <= n) : (idx += 1) {
                const line_v = at(ev, flines.u.t, idx);
                if (line_v.kind == .string) {
                    try lines.print(ev.arena, "\n  {s}", .{value.as_str(&ev.o, line_v)});
                    wrote_detail = true;
                }
            }
        }
        if (!wrote_detail) {
            const runner = get(ev, row, "runner").kind != .nil;
            const err_v = get(ev, row, "error");
            const text_v = get(ev, row, "text");
            const detail = if (runner and text_v.kind == .string)
                try text_of(ev, text_v)
            else if (err_v.kind == .string and value.as_str(&ev.o, err_v).len > 0)
                value.as_str(&ev.o, err_v)
            else
                try last_lines(ev.arena, try text_of(ev, get(ev, row, "tail")), STEP_DETAIL_LINES);
            var it: LineIter = .{ .s = detail };
            while (it.next()) |line| try lines.print(ev.arena, "\n  {s}", .{line});
        }
        const note = get(ev, row, "note");
        if (note.kind == .string and value.as_str(&ev.o, note).len > 0) {
            try lines.print(ev.arena, "\n  {s}", .{value.as_str(&ev.o, note)});
        }
    }
    if (not_run.len > 0) {
        if (lines.items.len > 0) try lines.append(ev.arena, '\n');
        try lines.print(ev.arena, "not run: {s}", .{try std.mem.join(ev.arena, ", ", not_run)});
    }
    if (c.context.root.len > 0) {
        if (try steps_lane.disk_warn_line(ev.arena, build_gate.free_bytes(c.context.root))) |warn| {
            if (lines.items.len > 0) try lines.append(ev.arena, '\n');
            try lines.appendSlice(ev.arena, warn);
        }
    }
    return lines.items;
}

/// Running-job summary line: `steps running 270 s: check ok 41 s; test running 229 s (job b7)`.
fn steps_running_text(
    ev: *Eval,
    id_text: []const u8,
    total_ms: Value,
    rows: TableId,
    count: i64,
) LuaFailure![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const total_str = try step_time_text(ev.arena, total_ms);
    try out.print(ev.arena, "steps running {s}", .{if (total_str.len > 0) total_str else "0 s"});
    const total_ms_i = step_ms_int(total_ms);
    var completed_ms: i64 = 0;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const row = at(ev, rows, i).u.t;
        if (!value.truthy(get(ev, row, "running"))) {
            completed_ms += step_ms_int(get(ev, row, "ms"));
        }
    }
    if (count > 0) {
        try out.appendSlice(ev.arena, ": ");
        i = 1;
        while (i <= count) : (i += 1) {
            if (i > 1) try out.appendSlice(ev.arena, "; ");
            const row = at(ev, rows, i).u.t;
            const name = try tostring(ev, get(ev, row, "name"));
            if (value.truthy(get(ev, row, "running"))) {
                const run_ms: i64 = @max(0, total_ms_i - completed_ms);
                const run_str = try step_time_text(ev.arena, value.int_value(run_ms));
                try out.print(ev.arena, "{s} running {s}", .{ name, run_str });
            } else if (value.truthy(get(ev, row, "ok"))) {
                const t_str = try step_time_text(ev.arena, get(ev, row, "ms"));
                if (t_str.len > 0) {
                    try out.print(ev.arena, "{s} ok {s}", .{ name, t_str });
                } else {
                    try out.print(ev.arena, "{s} ok", .{name});
                }
            } else {
                const t_str = try step_time_text(ev.arena, get(ev, row, "ms"));
                try out.print(
                    ev.arena,
                    "{s} FAILED exit {s}",
                    .{ name, try tostring(ev, get(ev, row, "exit")) },
                );
                if (t_str.len > 0) try out.print(ev.arena, ", {s}", .{t_str});
            }
        }
    }
    try out.print(ev.arena, " (job {s})", .{id_text});
    return out.items;
}

const ParsedStepsEnv = struct {
    entries: []const steps_lane.EnvEntry = &.{},
    path_override: ?[]const u8 = null,
};

fn parse_steps_dir(c: Call, list_t: TableId) LuaFailure!?[]const u8 {
    const ev = c.ev;
    const dir_v = get(ev, list_t, "dir");
    if (dir_v.kind == .nil) return null;
    if (dir_v.kind != .string) return c.fail("steps: dir must be a string");
    const dir_str = value.as_str(&ev.o, dir_v);
    if (dir_str.len == 0) return c.fail("steps: dir \"\" is not a folder");
    return dir_str;
}

fn parse_steps_env(c: Call, list_t: TableId) LuaFailure!ParsedStepsEnv {
    const ev = c.ev;
    const env_v = get(ev, list_t, "env");
    if (env_v.kind == .nil) return .{};
    if (!is_table(ev, env_v)) return c.fail("steps: env must be a table");
    var entries: std.ArrayList(steps_lane.EnvEntry) = .empty;
    var path_override: ?[]const u8 = null;
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, env_v.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) return c.fail("steps: env keys must be strings");
        const k = value.as_str(&ev.o, next.k);
        if (!steps_lane.is_valid_env_name(k)) {
            return c.failf(
                "steps: invalid env name \"{s}\" (must match [A-Za-z_][A-Za-z0-9_]*)",
                .{k},
            );
        }
        if (next.v.kind != .string) return c.failf("steps: env.{s} must be a string", .{k});
        const v = value.as_str(&ev.o, next.v);
        if (std.mem.eql(u8, k, "PATH")) path_override = v;
        try entries.append(ev.arena, .{ .key = k, .val = v });
    }
    return .{ .entries = entries.items, .path_override = path_override };
}

fn effective_path_env(c: Call, env_path: ?[]const u8) []const u8 {
    if (env_path) |p| return p;
    if (c.context.path_env.len > 0) return c.context.path_env;
    return "/usr/bin:/bin";
}

const StepsBgItem = struct {
    name: []const u8,
    raw_command: []const u8,
    admitted_command: []const u8,
    seconds: Value,
    refused: []const u8 = "",
};

fn steps_script(
    arena: Allocator,
    items: []const StepsBgItem,
    keep_going: bool,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 1..) |s, n| {
        const plan_line = try arena.print("{s} {d} {s}", .{ STEPS_PLAN_MARK, n, s.name });
        try out.print(arena, "echo {s}\n", .{try quote(arena, plan_line)});
    }
    if (keep_going) try out.appendSlice(arena, "fail_rc=0\n");
    for (items, 1..) |s, n| {
        const mark = try arena.print("{s} {d} {s} {s} {s}", .{
            GATE_MARK, n, GATE_COMMAND, GATE_NO_LOG, s.name,
        });
        if (s.refused.len > 0) {
            try out.print(
                arena,
                "echo {s}\nprintf '%s\\n' {s}\necho; echo \"{s}-end {d} -1 0\"\n",
                .{ try quote(arena, mark), try quote(arena, s.refused), GATE_MARK, n },
            );
            if (keep_going) {
                try out.appendSlice(arena, "fail_rc=1\n");
            } else {
                try out.appendSlice(arena, "exit 1\n");
            }
            continue;
        }
        try out.print(arena, "echo {s}; t=$SECONDS\n", .{try quote(arena, mark)});
        try out.print(arena, "(\n{s}\n)\nrc=$?\n", .{s.admitted_command});
        if (keep_going) {
            try out.print(
                arena,
                "echo; echo \"{s}-end {d} $rc $((SECONDS-t))\"; [ \"$rc\" = 0 ] || fail_rc=\"$rc\"\n",
                .{ GATE_MARK, n },
            );
        } else {
            try out.print(
                arena,
                "echo; echo \"{s}-end {d} $rc $((SECONDS-t))\"; [ \"$rc\" = 0 ] || exit \"$rc\"\n",
                .{ GATE_MARK, n },
            );
        }
    }
    if (keep_going) try out.appendSlice(arena, "exit \"$fail_rc\"\n");
    return out.items;
}

fn steps_job_output(c: Call, b: Value) LuaFailure![]const u8 {
    const ev = c.ev;
    const spill = try get_field(ev, b, "spill");
    if (spill.kind == .string and value.as_str(&ev.o, spill).len > 0) {
        return gate_output(c, spill);
    }
    const metadata = try get_field(ev, b, "metadata");
    const tail = if (metadata.kind == .table) get(ev, metadata.u.t, "tail") else NIL;
    if (tail.kind == .string) return value.as_str(&ev.o, tail);
    const t = try get_field(ev, b, "text");
    if (t.kind == .string) return value.as_str(&ev.o, t);
    return "";
}

fn parse_steps_plan_line(s: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, s, STEPS_PLAN_MARK ++ " ")) return null;
    const rest = s[STEPS_PLAN_MARK.len + 1 ..];
    const sp = std.mem.findScalar(u8, rest, ' ') orelse return null;
    if (sp == 0) return null;
    for (rest[0..sp]) |ch| if (!std.ascii.isDigit(ch)) return null;
    return rest[sp + 1 ..];
}

fn steps_bg_row(
    c: Call,
    s: GateCur,
    lines_of_step: []const []const u8,
    spill: Value,
    state: []const u8,
    end: ?GateEnd,
    path_env: []const u8,
) LuaFailure!TableId {
    const ev = c.ev;
    const step_text = try std.mem.join(ev.arena, "\n", lines_of_step);
    const ok = end != null and end.?.rc == 0;
    const rc: i64 = if (end) |e| e.rc else -1;
    const row = try new_table(ev);
    try put_text(ev, row, "name", s.name);
    try put_text(ev, row, "command", s.command);
    try put(ev, row, "ok", bool_value(ok));
    try put(ev, row, "exit", value.int_value(rc));
    if (end) |e| {
        if (rc != -1 or e.seconds > 0) {
            try put(ev, row, "ms", value.int_value(e.seconds * std.time.ms_per_s));
        }
    }
    try put(ev, row, "timed_out", bool_value(end == null and run_state(state) == .timeout));
    if (spill.kind == .string and std.mem.findScalar(u8, value.as_str(&ev.o, spill), '\n') == null) {
        try put(ev, row, "spill", spill);
    }
    try put_text(ev, row, "tail", try last_lines(ev.arena, step_text, STEP_TAIL_LINES));
    if (end == null and run_state(state) == .running) {
        try put(ev, row, "running", value.TRUE);
    } else if (!ok) {
        if (rc == -1 and step_text.len > 0) try put_text(ev, row, "error", step_text);
        const flines = try steps_lane.failure_lines_with_not_found(
            ev.arena,
            rc,
            step_text,
            s.command,
            path_env,
        );
        if (flines.len > 0) {
            try put(ev, row, "failure_lines", try string_list_table(ev, flines));
        }
        const saved = try save_step_log(c, s.name, step_text);
        if (saved.len > 0) {
            try put_text(ev, row, "log", saved);
        } else if (spill.kind == .string) {
            const sp_s = value.as_str(&ev.o, spill);
            if (sp_s.len > 0 and std.mem.findScalar(u8, sp_s, '\n') == null) {
                try put_text(ev, row, "log", sp_s);
            }
        }
    }
    return row;
}

fn steps_bg_rows(
    c: Call,
    rows: TableId,
    output: []const u8,
    spill: Value,
    state: []const u8,
    list: []const StepsBgItem,
    plan_names: *std.ArrayList([]const u8),
    path_env: []const u8,
) LuaFailure!i64 {
    const ev = c.ev;
    var count: i64 = 0;
    var cur: ?GateCur = null;
    var buf: std.ArrayList([]const u8) = .empty;
    var it: LineIter = .{ .s = output };
    while (it.next()) |line| {
        if (cur == null) {
            if (parse_steps_plan_line(line)) |pname| {
                try plan_names.append(ev.arena, pname);
                continue;
            }
        }
        const mark = std.mem.find(u8, line, GATE_MARK);
        const before = if (mark) |m| line[0..m] else line;
        if (cur != null and (mark == null or before.len > 0)) try buf.append(ev.arena, before);
        const m = mark orelse continue;
        const rest = line[m + GATE_MARK.len ..];
        const end_mark = "-end ";
        const end = if (std.mem.startsWith(u8, rest, end_mark))
            gate_end(rest[end_mark.len..])
        else
            null;
        if (end != null and cur != null) {
            if (buf.items.len > 0 and buf.items[buf.items.len - 1].len == 0) _ = buf.pop();
            count += 1;
            const row = try steps_bg_row(c, cur.?, buf.items, spill, state, end, path_env);
            try set_at(ev, rows, count, value.table_value(row));
            cur = null;
            buf.clearRetainingCapacity();
            continue;
        }
        const start = gate_start(rest) orelse continue;
        const n = start.n;
        const command = if (n >= 1 and n <= list.len) list[n - 1].raw_command else "";
        cur = .{ .kind = start.kind, .log = start.log, .name = start.name, .command = command };
    }
    if (cur) |s| {
        count += 1;
        const row = try steps_bg_row(c, s, buf.items, spill, state, null, path_env);
        try set_at(ev, rows, count, value.table_value(row));
    }
    return count;
}

fn steps_job(
    c: Call,
    id: Value,
    wait_value: Value,
    list: []const StepsBgItem,
    path_env: []const u8,
) LuaFailure![]const Value {
    const ev = c.ev;
    const wait = number_of(value.to_number(&ev.o, wait_value) orelse NIL) orelse
        return wait_error(c, wait_value);
    if (wait < 0) return c.fail("steps: wait must be >= 0");
    var left = wait;
    var b = try gate_poll(c, id, left);
    left -= GATE_BG_WAIT_MAX;
    var polls: u32 = 0;
    while (run_state(try text_of(ev, try get_field(ev, b, "state"))) == .running and
        left > 0 and polls < 64) : (polls += 1)
    {
        b = try gate_poll(c, id, left);
        left -= GATE_BG_WAIT_MAX;
    }
    const state_value = try get_field(ev, b, "state");
    const state = if (state_value.kind == .string) value.as_str(&ev.o, state_value) else "";
    const spill = try get_field(ev, b, "spill");
    const output = try steps_job_output(c, b);
    const rows = try new_list(ev);
    var parsed_plan: std.ArrayList([]const u8) = .empty;
    const count = try steps_bg_rows(c, rows, output, spill, state, list, &parsed_plan, path_env);

    var failed: ?[]const u8 = null;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const row = at(ev, rows, i).u.t;
        if (failed == null and !value.truthy(get(ev, row, "ok")) and !value.truthy(
            get(ev, row, "running"),
        )) failed = try text_of(ev, get(ev, row, "name"));
    }
    const id_text = try tostring(ev, id);
    const out = try new_table(ev);
    try put(ev, out, "job", id);
    try put(ev, out, "state", state_value);
    try put(ev, out, "steps", value.table_value(rows));
    const not_run = try new_list(ev);
    try put(ev, out, "not_run", value.table_value(not_run));

    if (run_state(state) == .running) {
        const text = try steps_running_text(
            ev,
            id_text,
            try get_field(ev, b, "ms"),
            rows,
            count,
        );
        if (failed) |name| try put_text(ev, out, "failed", name);
        try put_text(ev, out, "text", text);
        return lib.ret1(ev, text_result(ev, out));
    }

    const ended = run_state(state) == .ended;
    if (!ended and failed == null) {
        failed = if (count > 0) try tostring(
            ev,
            get(ev, at(ev, rows, count).u.t, "name"),
        ) else "steps";
    }
    const exit_number = number_of(try get_field(ev, b, "exit"));
    const ok = ended and exit_number != null and exit_number.? == 0 and failed == null;

    var all_names: std.ArrayList([]const u8) = .empty;
    if (list.len > 0) {
        for (list) |s| try all_names.append(ev.arena, s.name);
    } else {
        for (parsed_plan.items) |name| try all_names.append(ev.arena, name);
    }
    var not_run_names: std.ArrayList([]const u8) = .empty;
    for (all_names.items) |pname| {
        var seen = false;
        i = 1;
        while (i <= count and !seen) : (i += 1) {
            seen = std.mem.eql(u8, try tostring(ev, get(ev, at(ev, rows, i).u.t, "name")), pname);
        }
        if (seen) continue;
        try not_run_names.append(ev.arena, pname);
        try set_at(
            ev,
            not_run,
            @intCast(not_run_names.items.len),
            try value.str_copy(&ev.o, ev.arena, pname),
        );
    }
    const text = try steps_compact_text(ev, c, rows, count, not_run_names.items);
    try put(ev, out, "ok", bool_value(ok));
    if (failed) |name| try put_text(ev, out, "failed", name);
    try put_text(ev, out, "text", text);
    return lib.ret1(ev, text_result(ev, out));
}

fn steps_bg_start(
    c: Call,
    plan: []const Step,
    dir_opt: ?[]const u8,
    env_entries: []const steps_lane.EnvEntry,
    keep_going: bool,
    wait_v: Value,
    path_env: []const u8,
) LuaFailure![]const Value {
    const ev = c.ev;
    const wait_num = number_of(value.to_number(&ev.o, wait_v) orelse NIL) orelse
        return wait_error(c, wait_v);
    if (wait_num < 0) return c.fail("steps: wait must be >= 0");

    var items: std.ArrayList(StepsBgItem) = .empty;
    var any_allowed = false;
    var limit: f64 = 0;
    var stopped_early = false;
    for (plan) |step| {
        const admitted = try steps_lane.compose_bash_command(
            ev.arena,
            step.command,
            dir_opt,
            env_entries,
        );
        var refused: []const u8 = "";
        if (!stopped_early) {
            if (c.context.gate) |g| {
                const args_json = try ev.arena.print(
                    "{{\"command\":{f}}}",
                    .{std.json.fmt(admitted, .{})},
                );
                const chk = try g.check(g.context, ev.arena, "bash", args_json, 0);
                if (chk.refused.len > 0) {
                    refused = chk.refused;
                    if (!keep_going) stopped_early = true;
                }
            }
        }
        if (refused.len == 0 and !stopped_early) {
            any_allowed = true;
            const sec_v = either(step.seconds, value.int_value(GATE_STEP_SECONDS));
            limit += number_of(value.to_number(&ev.o, sec_v) orelse NIL) orelse
                return eval.throw(
                    ev,
                    "attempt to perform arithmetic on a non-number value (field 'seconds')",
                );
        }
        try items.append(ev.arena, .{
            .name = step.name,
            .raw_command = step.command,
            .admitted_command = admitted,
            .seconds = step.seconds,
            .refused = refused,
        });
        if (stopped_early) break;
    }

    // If every checked step was refused, return the failed result without starting a background job.
    if (!any_allowed) {
        const results = try new_list(ev);
        const not_run = try new_list(ev);
        var not_run_names: std.ArrayList([]const u8) = .empty;
        var failed: ?[]const u8 = null;
        var ran: i64 = 0;
        for (items.items) |it| {
            ran += 1;
            const row = try new_table(ev);
            try put_text(ev, row, "name", it.name);
            try put_text(ev, row, "command", it.raw_command);
            try put(ev, row, "ok", value.FALSE);
            try put(ev, row, "exit", value.int_value(-1));
            try put(ev, row, "timed_out", value.FALSE);
            try put_text(ev, row, "error", it.refused);
            try put_text(ev, row, "tail", it.refused);
            const flines = try steps_lane.failure_lines_of_text(ev.arena, it.refused);
            if (flines.len > 0) try put(ev, row, "failure_lines", try string_list_table(ev, flines));
            try set_at(ev, results, ran, value.table_value(row));
            if (failed == null) failed = it.name;
        }
        for (plan[items.items.len..], 1..) |step, idx| {
            try not_run_names.append(ev.arena, step.name);
            try set_at(ev, not_run, @intCast(idx), try value.str_copy(&ev.o, ev.arena, step.name));
        }
        const text = try steps_compact_text(ev, c, results, ran, not_run_names.items);
        const out = try new_table(ev);
        try put(ev, out, "ok", value.FALSE);
        if (failed) |name| try put_text(ev, out, "failed", name);
        try put(ev, out, "not_run", value.table_value(not_run));
        try put(ev, out, "steps", value.table_value(results));
        try put_text(ev, out, "text", text);
        return lib.ret1(ev, text_result(ev, out));
    }

    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", try steps_script(ev.arena, items.items, keep_going));
    try put(ev, bash_args, "background", value.TRUE);
    try put(ev, bash_args, "timeout", num_value(limit));
    const b = try c.call_tool("bash", value.table_value(bash_args), true);
    const id = try get_field(ev, b, "job");
    if (!value.truthy(id)) return c.failf(
        "steps: the background job did not start: {s}",
        .{try text_of(ev, try get_field(ev, b, "text"))},
    );
    return steps_job(c, id, wait_v, items.items, path_env);
}

/// Saves step output to the session log directory when bash did not spill it.
fn save_step_log(c: Call, prefix: []const u8, output: []const u8) Allocator.Error![]const u8 {
    const io = c.context.checks.io orelse return "";
    if (c.context.log_dir.len == 0) return "";
    var spill: @import("../harness/spill.zig").Spill = .{
        .io = io,
        .dir = c.context.log_dir,
    };
    return (try spill.write(c.ev.arena, prefix, output)) orelse "";
}

fn string_list_table(ev: *Eval, items: []const []const u8) LuaFailure!Value {
    const list = try new_list(ev);
    for (items, 1..) |item, idx| {
        try set_at(ev, list, @intCast(idx), try value.str_copy(&ev.o, ev.arena, item));
    }
    return value.table_value(list);
}

fn record_step(c: Call, record: red_green_mod.Record) Allocator.Error!void {
    const coordination = c.context.coordination orelse return;
    const save = coordination.test_record orelse return;
    try save(coordination.context, c.ev.arena, record);
}

fn row_exit_code(ev: *Eval, row: TableId) i64 {
    const v = get(ev, row, "exit");
    return if (v.kind == .int) v.u.i else -1;
}

const StepRowMode = enum { positional, lane };

fn put_runner_step_fields(
    ev: *Eval,
    row: TableId,
    kind: checks_config.Kind,
    t: TableId,
    mode: StepRowMode,
) LuaFailure!void {
    try put_text(ev, row, "runner", @tagName(kind));
    const FIELDS = [_][2][]const u8{
        .{ "ok", "ok" },
        .{ "exit", "exit_code" },
        .{ "ms", "ms" },
        .{ "timed_out", "timed_out" },
        .{ "failures", "failures" },
        .{ "leaks", "leaks" },
        .{ "results", "results" },
    };
    for (FIELDS) |pair| try put(ev, row, pair[0], get(ev, t, pair[1]));
    const log_field = switch (mode) {
        .positional => "spill",
        .lane => "log",
    };
    try put(ev, row, log_field, get(ev, t, "log"));
    if (mode == .lane) {
        const counts = try new_table(ev);
        try put(ev, counts, "passed", either(get(ev, t, "passed"), value.int_value(0)));
        try put(ev, counts, "failed", either(get(ev, t, "failed"), value.int_value(0)));
        try put(ev, counts, "ran", either(get(ev, t, "ran"), value.int_value(0)));
        try put(ev, counts, "cached", either(get(ev, t, "cached"), value.int_value(0)));
        const leaks_v = get(ev, t, "leaks");
        const leaks_n: i64 = if (is_table(ev, leaks_v)) value.raw_len(&ev.o, leaks_v.u.t) else 0;
        try put(ev, counts, "leaks", value.int_value(leaks_n));
        try put(ev, row, "counts", value.table_value(counts));

        var flines: std.ArrayList([]const u8) = .empty;
        const failures_v = get(ev, t, "failures");
        if (is_table(ev, failures_v)) {
            const n = value.raw_len(&ev.o, failures_v.u.t);
            var idx: i64 = 1;
            while (idx <= n and flines.items.len < steps_lane.FAILURE_LINES_MAX) : (idx += 1) {
                const item = at(ev, failures_v.u.t, idx);
                if (!is_table(ev, item)) continue;
                const name_s = try text_of(ev, get(ev, item.u.t, "name"));
                const msg_s = try text_of(ev, get(ev, item.u.t, "message"));
                const path_s = try text_of(ev, get(ev, item.u.t, "path"));
                const line_v = get(ev, item.u.t, "line");
                const line_n: i64 = if (line_v.kind == .int) line_v.u.i else 0;
                const summary_line = if (path_s.len > 0 and line_n > 0 and msg_s.len > 0)
                    try ev.arena.print("{s}:{d}: {s}: {s}", .{ path_s, line_n, name_s, msg_s })
                else if (msg_s.len > 0)
                    try ev.arena.print("{s}: {s}", .{ name_s, msg_s })
                else
                    name_s;
                if (summary_line.len > 0) try flines.append(ev.arena, summary_line);
            }
        }
        if (!value.truthy(get(ev, t, "ok")) and flines.items.len == 0) {
            const report_text = try text_of(ev, get(ev, t, "text"));
            const extra = try steps_lane.failure_lines_of_text(ev.arena, report_text);
            try flines.appendSlice(ev.arena, extra);
        }
        if (flines.items.len > 0) {
            try put(ev, row, "failure_lines", try string_list_table(ev, flines.items));
        }
    }
    try put_text(
        ev,
        row,
        "tail",
        try last_lines(ev.arena, try text_of(ev, get(ev, t, "text")), STEP_TAIL_LINES),
    );
    try put(ev, row, "text", get(ev, t, "text"));
    try put(ev, row, "error", get(ev, t, "error"));
}

const BashStepResult = struct {
    ok: bool,
    exit: i64,
    output: []const u8,
    log: []const u8,
};

fn run_bash_step(
    c: Call,
    row: TableId,
    name: []const u8,
    command: []const u8,
    raw_command: []const u8,
    seconds: Value,
    purpose: catalog_module.BashPurpose,
    mode: StepRowMode,
    path_env: []const u8,
) LuaFailure!BashStepResult {
    const ev = c.ev;
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command);
    try put(ev, bash_args, "timeout", seconds);
    const r = if (purpose == .test_runner)
        try c.call_tool_with("bash", value.table_value(bash_args), .test_runner)
    else
        try c.call_tool("bash", value.table_value(bash_args), true);
    const exit = try get_field(ev, r, "exit");
    if (!value.truthy(try get_field(ev, r, "ok")) and exit.kind == .nil) {
        // bash did not run it (a refusal, a busy shell): its text says why.
        const why = try text_of(ev, try get_field(ev, r, "text"));
        try put(ev, row, "ok", value.FALSE);
        try put(ev, row, "exit", value.int_value(-1));
        try put(ev, row, "timed_out", value.FALSE);
        try put_text(ev, row, "error", why);
        try put_text(ev, row, "tail", why);
        const flines = try steps_lane.failure_lines_of_text(ev.arena, why);
        if (flines.len > 0) {
            try put(ev, row, "failure_lines", try string_list_table(ev, flines));
        }
        if (mode == .lane) {
            const log_path = try save_step_log(c, name, why);
            if (log_path.len > 0) try put_text(ev, row, "log", log_path);
            return .{ .ok = false, .exit = -1, .output = why, .log = log_path };
        }
        return .{ .ok = false, .exit = -1, .output = why, .log = "" };
    }
    const killed = try text_of(ev, try get_field(ev, r, "killed"));
    const timed_out = std.mem.eql(u8, killed, "timeout");
    const ok = value.truthy(try get_field(ev, r, "ok"));
    try put(ev, row, "ok", bool_value(ok));
    const stopped = killed.len > 0;
    const exit_v = if (stopped) value.int_value(-1) else either(exit, value.int_value(-1));
    const exit_i: i64 = if (exit_v.kind == .int) exit_v.u.i else -1;
    try put(ev, row, "exit", exit_v);
    try put(ev, row, "ms", try get_field(ev, r, "ms"));
    try put(ev, row, "timed_out", bool_value(timed_out));
    const spill_v = try get_field(ev, r, "spill");
    if (mode == .positional) try put(ev, row, "spill", spill_v);
    try put(ev, row, "lines", try get_field(ev, r, "lines"));
    // The public run supplies an empty tail even when no tail was sampled.
    const metadata = try get_field(ev, r, "metadata");
    const tail = if (metadata.kind == .table) get(ev, metadata.u.t, "tail") else NIL;
    const output_v = either(tail, try get_field(ev, r, "text"));
    const output = try text_of(ev, output_v);
    const full_text = try text_of(ev, try get_field(ev, r, "text"));
    const log_source = if (full_text.len > 0) full_text else output;
    const log_path = blk: {
        if (mode == .positional and ok) break :blk "";
        const path = if (spill_v.kind == .string and value.as_str(&ev.o, spill_v).len > 0)
            value.as_str(&ev.o, spill_v)
        else
            try save_step_log(c, name, log_source);
        if (path.len > 0) try put_text(ev, row, "log", path);
        break :blk path;
    };
    try put_text(
        ev,
        row,
        "tail",
        try last_lines(ev.arena, output, STEP_TAIL_LINES),
    );
    if (timed_out and seconds.kind == .nil) try put_text(
        ev,
        row,
        "note",
        "timed out at the bash default limit: give the step seconds=N",
    );
    if (!ok) {
        const flines = try steps_lane.failure_lines_with_not_found(
            ev.arena,
            exit_i,
            log_source,
            raw_command,
            path_env,
        );
        if (flines.len > 0) try put(ev, row, "failure_lines", try string_list_table(ev, flines));
    }
    return .{ .ok = ok, .exit = exit_i, .output = log_source, .log = log_path };
}

const LaneStepKind = enum { check, fmt, tests };

const LaneStep = struct {
    kind: LaneStepKind,
    name: []const u8,
    cmd: []const u8,
    clean_skip: bool = false,
    tool_check: bool = false,
    use_runner: bool = false,
    derive_from_plan: bool = false,
    files: u32 = 0,
};

const PlanRunResult = union(enum) {
    filters: []const []const u8,
    err: struct {
        exit: i64,
        message: []const u8,
        output: []const u8,
    },
};

fn run_plan_filters(
    c: Call,
    command: []const u8,
    seconds: Value,
) LuaFailure!PlanRunResult {
    const ev = c.ev;
    const arena = ev.arena;
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command);
    try put(ev, bash_args, "timeout", seconds);
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const ok = value.truthy(try get_field(ev, r, "ok"));
    const exit_v = try get_field(ev, r, "exit");
    const exit_i: i64 = if (exit_v.kind == .int) exit_v.u.i else -1;
    const spill_v = try get_field(ev, r, "spill");
    const metadata = try get_field(ev, r, "metadata");
    const tail = if (metadata.kind == .table) get(ev, metadata.u.t, "tail") else NIL;
    const full_text = try text_of(ev, try get_field(ev, r, "text"));
    const output = if (full_text.len > 0) full_text else try text_of(ev, tail);
    if (!ok) {
        const msg = if (exit_v.kind == .nil)
            try arena.print("steps: plan command refused: {s}", .{output})
        else
            try arena.print("steps: plan command failed (exit {d})", .{exit_i});
        return .{ .err = .{ .exit = exit_i, .message = msg, .output = output } };
    }
    if (spill_v.kind == .string and value.as_str(&ev.o, spill_v).len > 0) {
        return .{ .err = .{
            .exit = 1,
            .message = try arena.print(
                "steps: plan output exceeds {d} bytes",
                .{steps_lane.PLAN_BYTES_MAX},
            ),
            .output = output,
        } };
    }
    return switch (try steps_lane.parse_plan_json(arena, output)) {
        .filters => |list| .{ .filters = list },
        .err => |why| .{ .err = .{ .exit = 1, .message = why, .output = output } },
    };
}

fn lua_steps_lane(c: Call, list_t: TableId) LuaFailure![]const Value {
    const ev = c.ev;
    const arena = ev.arena;
    const dir_opt = try parse_steps_dir(c, list_t);
    const parsed_env = try parse_steps_env(c, list_t);
    const path_env = effective_path_env(c, parsed_env.path_override);
    const keep_going = value.truthy(get(ev, list_t, "keep_going"));
    c.context.checks = try c.context.checks.reread(arena);
    const io = c.context.checks.io;
    const root = c.context.root;
    const default_seconds = get(ev, list_t, "seconds");

    const check_v = get(ev, list_t, "check");
    const want_check = check_v.kind == .nil or value.truthy(check_v);
    const check_override: ?[]const u8 = if (check_v.kind == .string)
        value.as_str(&ev.o, check_v)
    else
        null;

    const fmt_v = get(ev, list_t, "fmt");
    const want_fmt = fmt_v.kind == .nil or value.truthy(fmt_v);
    const fmt_override: ?[]const u8 = if (fmt_v.kind == .string)
        value.as_str(&ev.o, fmt_v)
    else
        null;

    const tests_v = get(ev, list_t, "tests");
    const want_tests = tests_v.kind == .nil or value.truthy(tests_v);

    var filters: std.ArrayList([]const u8) = .empty;
    try strings_into(ev, &filters, get(ev, list_t, "filters"));
    try strings_into(ev, &filters, get(ev, list_t, "names"));
    if (tests_v.kind == .string or is_table(ev, tests_v)) {
        try strings_into(ev, &filters, tests_v);
    }
    var packages: std.ArrayList([]const u8) = .empty;
    try strings_into(ev, &packages, get(ev, list_t, "packages"));

    const base_v = get(ev, list_t, "base");
    const base_override: []const u8 = if (base_v.kind == .string)
        value.as_str(&ev.o, base_v)
    else
        "";
    const subagent_base: []const u8 = if (c.context.coordination) |coord|
        if (coord.base) |read_base| try read_base(coord.context, arena) else ""
    else
        "";

    var plan: std.ArrayList(LaneStep) = .empty;
    if (want_check) {
        const has_check_tool = get(ev, c.context.tools, "check").kind != .nil;
        const resolved = try steps_lane.resolve_check(
            arena,
            io,
            root,
            c.context.checks,
            check_override,
            has_check_tool,
        );
        switch (resolved) {
            .command => |cmd| try plan.append(arena, .{
                .kind = .check,
                .name = "check",
                .cmd = cmd,
            }),
            .tool_check => try plan.append(arena, .{
                .kind = .check,
                .name = "check",
                .cmd = "check",
                .tool_check = true,
            }),
            .missing => |why| return c.fail(why),
        }
    }
    if (want_fmt) {
        const resolved = try steps_lane.resolve_fmt(
            arena,
            io,
            root,
            c.context.checks,
            fmt_override,
            base_override,
            subagent_base,
        );
        switch (resolved) {
            .command => |info| try plan.append(arena, .{
                .kind = .fmt,
                .name = "fmt",
                .cmd = info.cmd,
                .files = info.files,
            }),
            .clean => |info| try plan.append(arena, .{
                .kind = .fmt,
                .name = "fmt",
                .cmd = info.cmd,
                .clean_skip = true,
                .files = info.files,
            }),
            .err => |why| return c.fail(why),
        }
    }
    if (want_tests) {
        const derive_from_plan = filters.items.len == 0 and
            base_override.len > 0 and
            c.context.checks.plan.len > 0;
        const resolved = try steps_lane.resolve_tests(
            arena,
            io,
            root,
            c.context.checks,
            packages.items,
            filters.items,
        );
        switch (resolved) {
            .runner => |info| try plan.append(arena, .{
                .kind = .tests,
                .name = "tests",
                .cmd = info.cmd,
                .use_runner = true,
                .derive_from_plan = derive_from_plan,
            }),
            .zig_command => |cmd| try plan.append(arena, .{
                .kind = .tests,
                .name = "tests",
                .cmd = cmd,
                .derive_from_plan = derive_from_plan,
            }),
            .missing => |why| return c.fail(why),
        }
    }
    if (plan.items.len == 0) {
        return c.fail("steps: nothing to run (check, fmt and tests are all false)");
    }

    const results = try new_list(ev);
    const not_run = try new_list(ev);
    var failed: ?[]const u8 = null;
    var ran: i64 = 0;
    var skipped: i64 = 0;
    var derived_filters: ?[]const []const u8 = null;
    const has_test_run = get(ev, c.context.tools, "test_run").kind != .nil;

    for (plan.items) |step| {
        if (failed != null and !keep_going) {
            skipped += 1;
            try set_at(ev, not_run, skipped, try value.str_copy(&ev.o, arena, step.name));
            try record_step(c, .{
                .kind = switch (step.kind) {
                    .check => .check,
                    .fmt => .fmt,
                    .tests => .tests,
                },
                .cmd = step.cmd,
                .items = if (step.kind == .tests) packages.items else &.{},
                .names = if (step.kind == .tests) filters.items else &.{},
                .ok = false,
                .exit = -1,
                .ran = false,
                .from_steps = true,
            });
            continue;
        }

        const row = try new_table(ev);
        try put_text(ev, row, "name", step.name);
        try put_text(ev, row, "command", step.cmd);

        switch (step.kind) {
            .check => {
                if (step.tool_check) {
                    const check_args = try paths_table(ev, value.table_value(try new_list(ev)));
                    const r = try c.call_tool("check", check_args, true);
                    const answered = value.truthy(try get_field(ev, r, "ok"));
                    const report_text = try text_of(ev, try get_field(ev, r, "text"));
                    const said = try get_field(ev, r, "outcome");
                    const outcome = if (said.kind == .string)
                        check_outcome.tag_from_wire(value.as_str(&ev.o, said))
                    else
                        null;
                    const uncovered = std.mem.startsWith(u8, report_text, "no check for: ") and
                        outcome != .diagnostics and
                        std.mem.find(u8, report_text, "; not a clean result)") == null;
                    const ok = answered and (outcome == .clean or uncovered);
                    const exit_i: i64 = if (ok) 0 else 1;
                    try put(ev, row, "ok", bool_value(ok));
                    try put(ev, row, "exit", value.int_value(exit_i));
                    try put(ev, row, "timed_out", value.FALSE);
                    const tail_s = try last_lines(arena, report_text, STEP_TAIL_LINES);
                    try put_text(ev, row, "tail", tail_s);
                    const log_path = try save_step_log(c, "check", report_text);
                    if (log_path.len > 0) try put_text(ev, row, "log", log_path);
                    const flines = if (!ok)
                        try steps_lane.failure_lines_of_text(arena, report_text)
                    else
                        &.{};
                    if (flines.len > 0) {
                        try put(ev, row, "failure_lines", try string_list_table(ev, flines));
                    }
                    const counts = try new_table(ev);
                    try put(ev, counts, "errors", value.int_value(@intCast(flines.len)));
                    try put(ev, row, "counts", value.table_value(counts));
                    try record_step(c, .{
                        .kind = .check,
                        .cmd = step.cmd,
                        .ok = ok,
                        .exit = exit_i,
                        .from_steps = true,
                    });
                } else {
                    const composed = try steps_lane.compose_bash_command(
                        arena,
                        step.cmd,
                        dir_opt,
                        parsed_env.entries,
                    );
                    const res = try run_bash_step(
                        c,
                        row,
                        "check",
                        composed,
                        step.cmd,
                        default_seconds,
                        .tool,
                        .lane,
                        path_env,
                    );
                    const flines = if (!res.ok)
                        try steps_lane.failure_lines_of_text(arena, res.output)
                    else
                        &.{};
                    const counts = try new_table(ev);
                    try put(ev, counts, "errors", value.int_value(@intCast(flines.len)));
                    try put(ev, row, "counts", value.table_value(counts));
                    try record_step(c, .{
                        .kind = .check,
                        .cmd = step.cmd,
                        .ok = res.ok,
                        .exit = res.exit,
                        .from_steps = true,
                    });
                }
            },
            .fmt => {
                if (step.clean_skip) {
                    try put(ev, row, "ok", value.TRUE);
                    try put(ev, row, "exit", value.int_value(0));
                    try put(ev, row, "timed_out", value.FALSE);
                    try put_text(ev, row, "tail", "");
                    const counts = try new_table(ev);
                    try put(ev, counts, "files", value.int_value(0));
                    try put(ev, counts, "unformatted", value.int_value(0));
                    try put(ev, row, "counts", value.table_value(counts));
                    try record_step(c, .{
                        .kind = .fmt,
                        .cmd = step.cmd,
                        .ok = true,
                        .exit = 0,
                        .from_steps = true,
                    });
                } else {
                    const composed = try steps_lane.compose_bash_command(
                        arena,
                        step.cmd,
                        dir_opt,
                        parsed_env.entries,
                    );
                    const res = try run_bash_step(
                        c,
                        row,
                        "fmt",
                        composed,
                        step.cmd,
                        default_seconds,
                        .tool,
                        .lane,
                        path_env,
                    );
                    const flines = if (!res.ok)
                        try steps_lane.failure_lines_of_text(arena, res.output)
                    else
                        &.{};
                    const counts = try new_table(ev);
                    try put(ev, counts, "files", value.int_value(@intCast(step.files)));
                    try put(ev, counts, "unformatted", value.int_value(@intCast(flines.len)));
                    try put(ev, row, "counts", value.table_value(counts));
                    try record_step(c, .{
                        .kind = .fmt,
                        .cmd = step.cmd,
                        .ok = res.ok,
                        .exit = res.exit,
                        .from_steps = true,
                    });
                }
            },
            .tests => tests_blk: {
                var step_cmd = step.cmd;
                var step_use_runner = step.use_runner;
                if (step.derive_from_plan) {
                    const plan_raw = try checks_config.plan_command(
                        arena,
                        c.context.checks.plan,
                        base_override,
                    );
                    const plan_composed = try steps_lane.compose_bash_command(
                        arena,
                        plan_raw,
                        dir_opt,
                        parsed_env.entries,
                    );
                    switch (try run_plan_filters(c, plan_composed, default_seconds)) {
                        .filters => |plan_filters| {
                            derived_filters = plan_filters;
                            try filters.appendSlice(arena, plan_filters);
                            const updated = try steps_lane.resolve_tests(
                                arena,
                                io,
                                root,
                                c.context.checks,
                                packages.items,
                                filters.items,
                            );
                            switch (updated) {
                                .runner => |info| {
                                    step_cmd = info.cmd;
                                    step_use_runner = true;
                                },
                                .zig_command => |cmd| {
                                    step_cmd = cmd;
                                    step_use_runner = false;
                                },
                                .missing => |why| return c.fail(why),
                            }
                            try put_text(ev, row, "command", step_cmd);
                        },
                        .err => |info| {
                            try put_text(ev, row, "command", plan_raw);
                            try put(ev, row, "ok", value.FALSE);
                            try put(ev, row, "exit", value.int_value(info.exit));
                            try put(ev, row, "timed_out", value.FALSE);
                            try put_text(ev, row, "error", info.message);
                            const detail = if (info.output.len > 0) info.output else info.message;
                            try put_text(
                                ev,
                                row,
                                "tail",
                                try last_lines(arena, detail, STEP_TAIL_LINES),
                            );
                            const log_path = try save_step_log(c, "plan", detail);
                            if (log_path.len > 0) try put_text(ev, row, "log", log_path);
                            try put(
                                ev,
                                row,
                                "failure_lines",
                                try string_list_table(ev, &.{info.message}),
                            );
                            try record_step(c, .{
                                .kind = .tests,
                                .cmd = plan_raw,
                                .ok = false,
                                .exit = info.exit,
                                .from_steps = true,
                            });
                            break :tests_blk;
                        },
                    }
                }
                if (step_use_runner) {
                    const t = if (has_test_run) try test_run_route(
                        c,
                        .tests,
                        packages.items,
                        filters.items,
                        default_seconds,
                    ) else try run_runner(
                        c,
                        .tests,
                        packages.items,
                        filters.items,
                        default_seconds,
                    );
                    try put_runner_step_fields(ev, row, .tests, t, .lane);
                    try record_step(c, .{
                        .kind = .step,
                        .cmd = step_cmd,
                        .ok = value.truthy(get(ev, row, "ok")),
                        .exit = row_exit_code(ev, row),
                        .from_steps = true,
                    });
                } else {
                    const composed = try steps_lane.compose_bash_command(
                        arena,
                        step_cmd,
                        dir_opt,
                        parsed_env.entries,
                    );
                    const res = try run_bash_step(
                        c,
                        row,
                        "tests",
                        composed,
                        step_cmd,
                        default_seconds,
                        .test_runner,
                        .lane,
                        path_env,
                    );
                    const report = try test_report.parse(arena, .zig, res.output);
                    const step_ok = res.ok and report.failed == 0 and report.leaks.len == 0;
                    const failed_count: u32 = if (!step_ok and report.failed == 0)
                        1
                    else
                        report.failed;
                    const passed_count: u32 = if (step_ok and
                        report.passed == 0 and
                        report.ok_uncounted > 0)
                        1
                    else
                        report.passed;
                    try put(ev, row, "ok", bool_value(step_ok));
                    const counts = try new_table(ev);
                    const ran_count: i64 = @intCast(passed_count + failed_count);
                    try put(ev, counts, "passed", value.int_value(@intCast(passed_count)));
                    try put(ev, counts, "failed", value.int_value(@intCast(failed_count)));
                    try put(ev, counts, "ran", value.int_value(ran_count));
                    try put(ev, counts, "cached", value.int_value(@intCast(report.cached)));
                    try put(ev, counts, "leaks", value.int_value(@intCast(report.leaks.len)));
                    try put(ev, row, "counts", value.table_value(counts));
                    const flines = if (!step_ok)
                        try steps_lane.failure_lines_of_report(arena, report, res.output)
                    else
                        &.{};
                    if (flines.len > 0) {
                        try put(ev, row, "failure_lines", try string_list_table(ev, flines));
                    } else {
                        try put(ev, row, "failure_lines", NIL);
                    }
                    const failed_ids = try arena.alloc([]const u8, report.failures.len);
                    for (report.failures, failed_ids) |item, *id| {
                        id.* = try red_green_mod.failure_id(arena, item.pkg, item.name);
                    }
                    try record_step(c, .{
                        .kind = .tests,
                        .cmd = step_cmd,
                        .names = filters.items,
                        .ok = step_ok,
                        .exit = res.exit,
                        .passed = passed_count,
                        .failed = failed_ids,
                        .from_steps = true,
                    });
                }
            },
        }
        ran += 1;
        try set_at(ev, results, ran, value.table_value(row));
        if (!value.truthy(get(ev, row, "ok")) and failed == null) failed = step.name;
    }

    var not_run_names: std.ArrayList([]const u8) = .empty;
    for (plan.items[@intCast(ran)..]) |step| try not_run_names.append(arena, step.name);
    const base_text = try steps_compact_text(
        ev,
        c,
        results,
        ran,
        not_run_names.items,
    );
    const text = if (derived_filters) |df| blk: {
        const line = if (df.len > 0)
            try arena.print(
                "filters from the plan: {s}",
                .{try std.mem.join(arena, ", ", df)},
            )
        else
            "filters from the plan: (none)";
        break :blk if (base_text.len > 0)
            try arena.print("{s}\n{s}", .{ base_text, line })
        else
            line;
    } else base_text;
    const out = try new_table(ev);
    try put(ev, out, "ok", bool_value(failed == null));
    if (failed) |name| try put_text(ev, out, "failed", name);
    try put(ev, out, "not_run", value.table_value(not_run));
    try put(ev, out, "steps", value.table_value(results));
    if (derived_filters) |df| {
        try put(ev, out, "filters", try string_list_table(ev, df));
        try put_text(ev, out, "filters_source", "plan");
    }
    try put_text(ev, out, "text", text);
    return lib.ret1(ev, text_result(ev, out));
}

/// steps{...}: runs each command in order until one fails; the others are not run.
/// With lane-check fields (`filters`, `tests`, `check`, `fmt`, `packages`, `base`) and no
/// positional commands, runs project check, changed-file fmt check, and filtered tests in order.
fn lua_steps(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const usage = comptime SPECS.get(.steps).usage ++ ": name and command per step";
    const list = lib.arg(args, 0);
    if (!is_table(ev, list)) return c.fail(usage);
    const has_positional = at(ev, list.u.t, 1).kind != .nil;
    const job_v = get(ev, list.u.t, "job");
    const has_job = value.truthy(job_v);
    var has_lane_field = false;
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, list.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const k = value.as_str(&ev.o, next.k);
        const field = std.meta.stringToEnum(StepsField, k) orelse return c.failf(
            "steps: unknown field {s}; {s}",
            .{ k, usage },
        );
        if (has_job) {
            if (field != .job and field != .wait) return c.fail("steps: job takes only wait");
        } else if (has_positional) {
            switch (field) {
                .seconds, .dir, .env, .keep_going, .wait => {},
                else => return c.failf("steps: unknown field {s}; {s}", .{ k, usage }),
            }
        } else {
            switch (field) {
                .check, .fmt, .tests, .filters, .names, .packages, .base => has_lane_field = true,
                .seconds, .dir, .env, .keep_going, .wait, .job => {},
            }
        }
    }
    if (has_job) {
        if (has_positional) return c.fail("steps: job takes only wait");
        const wait_v = either(get(ev, list.u.t, "wait"), value.int_value(STEPS_WAIT_SECONDS));
        return steps_job(c, job_v, wait_v, &.{}, effective_path_env(c, null));
    }
    if (!has_positional) {
        if (has_lane_field) return lua_steps_lane(c, list.u.t);
        return c.fail(usage);
    }
    const dir_opt = try parse_steps_dir(c, list.u.t);
    const parsed_env = try parse_steps_env(c, list.u.t);
    const path_env = effective_path_env(c, parsed_env.path_override);
    const keep_going = value.truthy(get(ev, list.u.t, "keep_going"));
    const wait_v = truthy_or_nil(get(ev, list.u.t, "wait"));
    const default_seconds = get(ev, list.u.t, "seconds");
    var plan: std.ArrayList(Step) = .empty;
    const count = value.raw_len(&ev.o, list.u.t);
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const s = at(ev, list.u.t, i);
        if (s.kind == .nil) break;
        var step = try step_of(ev, s) orelse {
            if (is_table(ev, s) and either(get(ev, s.u.t, "name"), at(ev, s.u.t, 1)).kind != .nil) {
                return c.failf("steps: step {d} has no command; {s}", .{ i, usage });
            }
            return c.fail(usage);
        };
        step.seconds = either(step.seconds, default_seconds);
        try plan.append(ev.arena, step);
    }
    if (wait_v.kind != .nil) {
        return steps_bg_start(
            c,
            plan.items,
            dir_opt,
            parsed_env.entries,
            keep_going,
            wait_v,
            path_env,
        );
    }
    // The runners of the test_run tool, read once per steps{} call before the first step.
    const runners = if (dir_opt == null and parsed_env.entries.len == 0)
        try test_run_runners(c)
    else
        NIL;
    const results = try new_list(ev);
    const not_run = try new_list(ev);
    var failed: ?[]const u8 = null;
    var ran: i64 = 0;
    var skipped: i64 = 0;
    for (plan.items) |step| {
        if (failed != null and !keep_going) {
            skipped += 1;
            try set_at(ev, not_run, skipped, try value.str_copy(&ev.o, ev.arena, step.name));
            try record_step(c, .{
                .kind = .step,
                .cmd = step.command,
                .ok = false,
                .exit = -1,
                .ran = false,
                .from_steps = true,
            });
            continue;
        }
        const row = try new_table(ev);
        try put_text(ev, row, "name", step.name);
        try put_text(ev, row, "command", step.command);
        // A step whose command is the project's tests or headless runner runs as tests{} or
        // headless{}: its row has the parsed report (only without dir/env overrides).
        const runner = try step_runner_of(ev, runners, step.command);
        if (runner) |match| {
            const t = try test_run_route(c, match.kind, match.items, &.{}, step.seconds);
            try put_runner_step_fields(ev, row, match.kind, t, .positional);
            try record_step(c, .{
                .kind = .step,
                .cmd = step.command,
                .ok = value.truthy(get(ev, row, "ok")),
                .exit = row_exit_code(ev, row),
                .from_steps = true,
            });
        } else {
            const composed = try steps_lane.compose_bash_command(
                ev.arena,
                step.command,
                dir_opt,
                parsed_env.entries,
            );
            const res = try run_bash_step(
                c,
                row,
                step.name,
                composed,
                step.command,
                step.seconds,
                .tool,
                .positional,
                path_env,
            );
            try record_step(c, .{
                .kind = .step,
                .cmd = step.command,
                .ok = res.ok,
                .exit = res.exit,
                .from_steps = true,
            });
        }
        ran += 1;
        try set_at(ev, results, ran, value.table_value(row));
        if (!value.truthy(get(ev, row, "ok")) and failed == null) failed = step.name;
    }
    var not_run_names: std.ArrayList([]const u8) = .empty;
    for (plan.items[@intCast(ran)..]) |step| try not_run_names.append(ev.arena, step.name);
    const text = try steps_compact_text(
        ev,
        c,
        results,
        ran,
        not_run_names.items,
    );
    const out = try new_table(ev);
    try put(ev, out, "ok", bool_value(failed == null));
    if (failed) |name| try put_text(ev, out, "failed", name);
    try put(ev, out, "not_run", value.table_value(not_run));
    try put(ev, out, "steps", value.table_value(results));
    try put_text(ev, out, "text", text);
    return lib.ret1(ev, text_result(ev, out));
}

/// tail{path, n, match, regex} or tail(path): the last lines of a log, or its last matches.
fn lua_tail(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    var given = lib.arg(args, 0);
    if (given.kind == .string) {
        const t = try new_table(ev);
        try put(ev, t, "path", given);
        given = value.table_value(t);
    }
    const t = try c.named(given);
    const path = try c.required(t, "path");
    const n_value = either(get(ev, t, "n"), value.int_value(30));
    if (n_value.kind != .int or n_value.u.i < 1 or n_value.u.i > TAIL_MAX) return c.fail(
        "tail: n is a count of lines (30)",
    );
    const n = n_value.u.i;
    // A path that is no text is its text form: a table or a function is its type name, and the
    // file test of the command names it.
    const path_text = switch (path.kind) {
        .string, .int, .float, .bool => try tostring(ev, path),
        else => value.type_name(path),
    };
    const p = try quote(ev.arena, path_text);
    const pattern = get(ev, t, "match");
    var command: std.ArrayList(u8) = .empty;
    try command.print(
        ev.arena,
        "[ -f {s} ] || {{ echo \"no such file: \"{s}; exit 2; }}; ",
        .{ p, p },
    );
    if (pattern.kind != .nil) {
        const flag: []const u8 = if (value.truthy(get(ev, t, "regex"))) "E" else "F";
        try command.print(
            ev.arena,
            "grep -n{s} -e {s} -- {s} | tail -n {d}",
            .{ flag, try quote(ev.arena, try tostring(ev, pattern)), p, n },
        );
    } else {
        try command.print(ev.arena, "awk 'END{{print NR}}' {s} && tail -n {d} {s}", .{ p, n, p });
    }
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command.items);
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    const ok = value.truthy(try get_field(ev, r, "ok"));
    // A failed command gives the whole bash text without a Lua location.
    if (!ok) {
        const text_value = try get_field(ev, r, "text");
        const failed_text = if (text_value.kind == .nil) output else try tostring(ev, text_value);
        return eval.throw(ev, try ev.arena.print("tail: {s}", .{failed_text}));
    }
    const items = try new_list(ev);
    var count: i64 = 0;
    var text: std.ArrayList(u8) = .empty;
    var total: ?i64 = null;
    var it: LineIter = .{ .s = output };
    if (pattern.kind == .nil) {
        const first = it.next();
        if (first != null and all_digits(first.?)) total = std.fmt.parseInt(
            i64,
            first.?,
            10,
        ) catch null;
        if (total == null) return c.failf("tail: {s}", .{output});
        var got: std.ArrayList([]const u8) = .empty;
        while (it.next()) |line| try got.append(ev.arena, line);
        for (got.items, 1..) |line, i| {
            try add_line(
                ev,
                items,
                &count,
                &text,
                total.? - @as(i64, @intCast(got.items.len)) + @as(i64, @intCast(i)),
                line,
            );
        }
    } else {
        while (it.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (!all_digits(line[0..colon])) continue;
            const number = std.fmt.parseInt(i64, line[0..colon], 10) catch continue;
            try add_line(ev, items, &count, &text, number, line[colon + 1 ..]);
        }
    }
    const out = try new_table(ev);
    try put(ev, out, "items", value.table_value(items));
    try put_text(ev, out, "text", text.items);
    if (total) |x| try put(ev, out, "total", value.int_value(x));
    return lib.ret1(ev, text_result(ev, out));
}

/// One {line, text} item of tail and its "%6d\t%s" line.
fn add_line(
    ev: *Eval,
    items: TableId,
    count: *i64,
    text: *std.ArrayList(u8),
    number: i64,
    line: []const u8,
) LuaFailure!void {
    const item = try new_table(ev);
    try put(ev, item, "line", value.int_value(number));
    try put_text(ev, item, "text", line);
    count.* += 1;
    try set_at(ev, items, count.*, value.table_value(item));
    if (text.items.len > 0) try text.append(ev.arena, '\n');
    try text.print(ev.arena, "{d:>6}\t{s}", .{ @as(u64, @intCast(@max(number, 0))), line });
}

/// A whole count from 0 to WAIT_S_MAX (an integral float counts), or null.
fn whole_seconds(v: Value) ?i64 {
    const n: i64 = switch (v.kind) {
        .int => v.u.i,
        .float => if (std.math.isFinite(v.u.f) and @floor(v.u.f) == v.u.f and
            @abs(v.u.f) <= WAIT_S_MAX) @intFromFloat(v.u.f) else return null,
        else => return null,
    };
    return if (n >= 0 and n <= WAIT_S_MAX) n else null;
}

/// The loop of wait_for: test every `every` seconds until the test holds or `seconds` pass;
/// it prints "__FOUND__ N" or "__TIMEOUT__ N" with the seconds that passed.
fn wait_loop(
    arena: Allocator,
    test_text: []const u8,
    seconds: i64,
    every: []const u8,
) Allocator.Error![]const u8 {
    return arena.print(
        "s=$(date +%s); while :; do if {s}; then echo \"__FOUND__ $(( $(date +%s) - s ))\"; " ++
            "break; fi; if [ $(( $(date +%s) - s )) -ge {d} ]; then echo \"__TIMEOUT__ $(( " ++
            "$(date +%s) - s ))\"; break; fi; sleep {s}; done; ",
        .{ test_text, seconds, every },
    );
}

/// wait_for{path|command|pid, match, seconds, every, regex}: polls until the log or the output
/// of the command holds match, or until the process ends; job=ID waits on an owned background
/// job (wait_job).
fn lua_wait_for(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try c.named(lib.arg(args, 0));
    const seconds_value = either(get(ev, t, "seconds"), value.int_value(120));
    const every_value = either(get(ev, t, "every"), value.int_value(2));
    const seconds = whole_seconds(seconds_value);
    const every: f64 = switch (every_value.kind) {
        .int => @floatFromInt(every_value.u.i),
        .float => every_value.u.f,
        else => -1,
    };
    if (seconds == null or !(every > 0) or !std.math.isFinite(every)) return c.fail(
        "wait_for: seconds is a whole count (120), every a positive finite number (2)",
    );
    const path = get(ev, t, "path");
    const command = get(ev, t, "command");
    const pid = get(ev, t, "pid");
    const pattern = get(ev, t, "match");
    if (get(ev, t, "job").kind != .nil) return wait_job(c, t, seconds.?, every);
    for ([_][]const u8{ "fail", "progress", "idle_seconds", "max_seconds" }) |field| {
        if (get(ev, t, field).kind != .nil) return c.fail(
            "wait_for: fail/progress/idle_seconds/max_seconds require an owned job",
        );
    }
    const modes = @as(u8, @intFromBool(path.kind != .nil)) + @intFromBool(
        command.kind != .nil,
    ) + @intFromBool(pid.kind != .nil);
    if (modes != 1) return c.fail(
        comptime "wait_for: give one of path, command or pid: " ++ SPECS.get(.wait_for).usage,
    );
    if (pid.kind == .nil and (pattern.kind != .string or pattern.n == 0)) return c.fail(
        "wait_for: match is required with path or command (the text to wait for)",
    );
    if (pid.kind != .nil and (pid.kind != .int or pid.u.i < 1)) return c.fail(
        "wait_for: pid is a process id (a whole number from 1)",
    );
    const s = seconds.?;
    const every_text = try tostring(ev, every_value);
    const flag: []const u8 = if (value.truthy(get(ev, t, "regex"))) "-E" else "-F";
    var cmd: []const u8 = undefined;
    if (pid.kind != .nil) {
        const test_text = try ev.arena.print("! ps -p {d} >/dev/null 2>&1", .{pid.u.i});
        cmd = try ev.arena.print(
            "{s}ps -o pid=,etime=,args= -p {d}",
            .{ try wait_loop(ev.arena, test_text, s, every_text), pid.u.i },
        );
    } else {
        const m = try quote(ev.arena, try tostring(ev, pattern));
        if (path.kind != .nil) {
            const p = try quote(ev.arena, try tostring(ev, path));
            const test_text = try ev.arena.print(
                "grep {s} -e {s} -q -- {s} 2>/dev/null",
                .{ flag, m, p },
            );
            cmd = try ev.arena.print(
                "{s}grep {s} -e {s} -n -m 1 -- {s} 2>/dev/null | sed \"s/^/__LINE__ /\"; tail " ++
                    "-n 20 {s} 2>/dev/null",
                .{ try wait_loop(ev.arena, test_text, s, every_text), flag, m, p, p },
            );
        } else {
            const run = try tostring(ev, command);
            const test_text = try ev.arena.print(
                "out=$( ({s}) 2>&1 ); printf \"%s\\n\" \"$out\" | grep {s} -e {s} -q",
                .{ run, flag, m },
            );
            cmd = try ev.arena.print(
                "{s}printf \"%s\\n\" \"$out\" | grep {s} -e {s} -n -m 1 | sed \"s/^/__LINE__ " ++
                    "/\"; printf \"%s\\n\" \"$out\" | tail -n 20",
                .{ try wait_loop(ev.arena, test_text, s, every_text), flag, m },
            );
        }
    }
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", cmd);
    try put(ev, bash_args, "timeout", value.int_value(s + 30));
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    // The loop's last command can end nonzero (no such log, no such pid): its whole text, the
    // exit line included, is the wait's evidence. A call that ran no command fails with its text.
    var output = try text_of(ev, try get_field(ev, r, "text"));
    const exited = (try get_field(ev, r, "exit")).kind != .nil and
        !value.truthy(try get_field(ev, r, "killed"));
    if (!value.truthy(try get_field(ev, r, "ok")) and !exited) return c.fail(output);
    const spill = try get_field(ev, r, "spill");
    if (spill.kind == .string) {
        const file = try c.context.read_file(ev, try text_of(ev, spill));
        if (file.err.len == 0 and !file.binary) output = file.content;
    }
    const marker = wait_marker(output);
    var line: ?[]const u8 = null;
    if (std.mem.find(u8, output, "__LINE__ ")) |pos| {
        const rest = output[pos + "__LINE__ ".len ..];
        line = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
    }
    var tail_text: std.ArrayList(u8) = .empty;
    var it: LineIter = .{ .s = output };
    var kept: u32 = 0;
    while (it.next()) |l| {
        if (marker_word(l) != null) continue;
        if (kept > 0) try tail_text.append(ev.arena, '\n');
        try tail_text.appendSlice(ev.arena, l);
        kept += 1;
    }
    const found = if (marker) |m| std.mem.eql(u8, m.word, "FOUND") else false;
    var text: std.ArrayList(u8) = .empty;
    if (found and pid.kind != .nil) {
        try text.print(ev.arena, "pid {d} ended after {s} s", .{ pid.u.i, marker.?.seconds });
    } else if (found) {
        const matched = line orelse try tostring(ev, pattern);
        try text.print(ev.arena, "found after {s} s: {s}", .{ marker.?.seconds, matched });
    } else {
        const waited = if (marker) |m| m.seconds else try ev.arena.print("{d}", .{s});
        const what = if (pid.kind != .nil) "the process still runs" else try tostring(ev, pattern);
        try text.print(ev.arena, "not found in {s} s ({s})", .{ waited, what });
    }
    if (tail_text.items.len > 0) try text.print(ev.arena, "\n{s}", .{tail_text.items});
    const out = try new_table(ev);
    try put(ev, out, "found", bool_value(found));
    if (line) |l| try put_text(ev, out, "line", l);
    try put_text(ev, out, "reason", if (found) "matched" else "timeout");
    if (marker) |m| {
        const seconds_waited = std.fmt.parseInt(i64, m.seconds, 10) catch 0;
        try put(ev, out, "seconds", value.int_value(seconds_waited));
    }
    try put_text(ev, out, "tail", tail_text.items);
    try put_text(ev, out, "text", text.items);
    return lib.ret1(ev, text_result(ev, out));
}

/// The first `__WORD__ SECONDS` marker of the wait loop's output.
const WaitMarker = struct { word: []const u8, seconds: []const u8 };

fn wait_marker(s: []const u8) ?WaitMarker {
    var pos: usize = 0;
    while (pos + 2 <= s.len) : (pos += 1) {
        const word = marker_word(s[pos..]) orelse continue;
        const rest = s[pos + word.len + "____ ".len ..];
        var k: usize = 0;
        while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
        if (k > 0) return .{ .word = word, .seconds = rest[0..k] };
    }
    return null;
}

/// The WORD of a text that starts with `__WORD__ ` (WORD in capitals), or null.
fn marker_word(s: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, s, "__")) return null;
    var j: usize = 2;
    while (j < s.len and std.ascii.isUpper(s[j])) j += 1;
    if (j == 2 or !std.mem.startsWith(u8, s[j..], "__ ")) return null;
    return s[2..j];
}

const WAIT_WINDOW_BYTES: usize = 65536;
const WAIT_DIAG_BYTES: usize = 2048;
const WAIT_DIAG_LINES: usize = 20;
const WAIT_POLL_MAX: f64 = 120;
const WAIT_SNAPSHOT_SECONDS: f64 = 5;
const WAIT_MIN_SNAPSHOT_SECONDS: f64 = 0.05;
/// The most status reads of one wait: each waits for the job up to `every` seconds.
const WAIT_POLLS_MAX: u32 = 100_000;

const WaitReason = enum {
    producer_cancelled,
    producer_timeout,
    producer_failed,
    failed_pattern,
    matched,
    producer_exited,
    timeout,
    idle,
};

/// What the wait reads of an owned job's state.
const JobState = enum { running, exited, failed, timeout, cancelled };

fn job_state(state: []const u8) ?JobState {
    const map = std.StaticStringMap(JobState).initComptime(.{
        .{ "running", .running }, .{ "ended", .exited },
        .{ "timeout", .timeout }, .{ "cancelled", .cancelled },
    });
    return map.get(state);
}

/// wait_for{job=ID, match, fail?, progress?, idle_seconds?, max_seconds?, path?}: the owned
/// background job gives its identity, its end, its run time and its output file (bash{job=,
/// status_only=true}); the log at `path`, else that file, is read for match and fail. Progress
/// counts only as the integer that the `progress` regex captures, and only when it grows.
fn wait_job(c: Call, t: TableId, seconds: i64, every: f64) LuaFailure![]const Value {
    const ev = c.ev;
    const id = get(ev, t, "job");
    const pattern = get(ev, t, "match");
    const fail_pattern = get(ev, t, "fail");
    const progress = get(ev, t, "progress");
    const id_ok = (id.kind == .string and id.n > 0) or id.kind == .int;
    if (!id_ok or get(ev, t, "command").kind != .nil or get(
        ev,
        t,
        "pid",
    ).kind != .nil) return c.fail(
        "wait_for: job is an owned background job id; command and pid cannot bind it",
    );
    if (pattern.kind != .string or pattern.n == 0) return c.fail(
        "wait_for: nonempty match is required with job",
    );
    const secs: f64 = @floatFromInt(seconds);
    const max_value = get(ev, t, "max_seconds");
    const max_whole: ?i64 = if (max_value.kind == .nil) seconds else whole_seconds(max_value);
    const max_secs: f64 = @floatFromInt(max_whole orelse 0);
    const idle_value = get(ev, t, "idle_seconds");
    const idle: ?f64 = if (idle_value.kind == .nil) null else number_of(idle_value);
    const no_progress = progress.kind != .string or progress.n == 0;
    const idle_bad = (idle_value.kind != .nil and idle == null) or (idle != null and !(idle.? > 0));
    if (max_whole == null or max_secs < secs or idle_bad or
        ((secs < max_secs or idle != null) and no_progress) or (secs < max_secs and seconds == 0))
    {
        return c.fail(
            "wait_for: max_seconds is a whole count >= seconds; extensions and positive " ++
                "idle_seconds require progress (regex with an integer capture)",
        );
    }
    if (fail_pattern.kind != .nil and
        (fail_pattern.kind != .string or fail_pattern.n == 0)) return c.fail(
        "wait_for: fail is nonempty explicit failure text (regex=true applies)",
    );
    if (progress.kind != .nil and no_progress) return c.fail(
        "wait_for: progress is a regex with an integer capture",
    );
    const regex = value.truthy(get(ev, t, "regex"));
    const match_text = try text_of(ev, pattern);
    const fail_text: ?[]const u8 = if (fail_pattern.kind == .nil) null else try text_of(
        ev,
        fail_pattern,
    );
    const progress_text: ?[]const u8 = if (no_progress) null else try text_of(ev, progress);
    // Invalid expressions fail before the wait, also when the log is absent.
    if (regex) {
        _ = try regex_find(c, "", match_text);
        if (fail_text) |x| _ = try regex_find(c, "", x);
    }
    if (progress_text) |x| _ = try regex_find(c, "", x);
    var job = try job_status(c, id, null);
    const start_ms = number_of(try get_field(ev, job, "ms")) orelse return c.fail(
        "wait_for: the job's status has no ms",
    );
    const given = get(ev, t, "path");
    const path_value = if (given.kind == .string and given.n > 0) given else try get_field(
        ev,
        job,
        "spill",
    );
    if (path_value.kind != .string or path_value.n == 0) return c.fail(
        "wait_for: job has no output path; give path explicitly",
    );
    const path = try quote(ev.arena, try text_of(ev, path_value));
    var elapsed: f64 = 0;
    var deadline = secs;
    var counter: ?i64 = null;
    var checkpoint: ?i64 = null;
    var last_progress: f64 = 0;
    var extensions: i64 = 0;
    var first = true;
    var polls: u32 = 0;
    // Bounded by WAIT_POLLS_MAX polls and max_secs.
    while (true) : (polls += 1) {
        elapsed = @max(elapsed, try seconds_since(c, job, start_ms));
        var log = try job_log(c, path, max_secs, elapsed);
        const observed = try job_status(c, id, null);
        elapsed = @max(elapsed, try seconds_since(c, observed, start_ms));
        const was_running = try job_state_of(c, job) == .running;
        job = observed;
        const state = try job_state_of(c, job);
        // One more read after an end that raced the first one.
        if (was_running and state != .running) log = try job_log(c, path, max_secs, elapsed);
        // A line still being written is no match and no progress.
        if (state == .running) log = log[0..if (std.mem.findScalarLast(
            u8,
            log,
            '\n',
        )) |nl| nl + 1 else 0];
        var line: ?[]const u8 = null;
        var failure: ?[]const u8 = null;
        var it: LineIter = .{ .s = log };
        while (it.next()) |l| {
            if (fail_text) |x| {
                if (try holds(c, l, x, regex)) failure = utf8_cut(l, WAIT_DIAG_BYTES);
            }
            if (line == null and try holds(c, l, match_text, regex)) line = utf8_cut(
                l,
                WAIT_DIAG_BYTES,
            );
        }
        const native_failure = state != .running and state != .exited;
        if (progress_text) |x| {
            if (!native_failure and failure == null) {
                it = .{ .s = log };
                while (it.next()) |l| {
                    const n = try progress_of(c, l, x) orelse continue;
                    if (counter == null) {
                        counter = n;
                        checkpoint = n;
                    } else if (n > counter.?) {
                        counter = n;
                        last_progress = elapsed;
                    }
                }
            }
        }
        // The log written before this wait is no progress of it.
        if (first) {
            checkpoint = counter;
            first = false;
        }
        var reason: ?WaitReason = switch (state) {
            .cancelled => .producer_cancelled,
            .timeout => .producer_timeout,
            .failed => .producer_failed,
            else => null,
        };
        if (reason == null) {
            if (failure != null) {
                reason = .failed_pattern;
            } else if (line != null) {
                reason = .matched;
            } else if (state == .exited) {
                reason = .producer_exited;
            } else if (elapsed >= max_secs or polls >= WAIT_POLLS_MAX) {
                reason = .timeout;
            } else if (idle != null and elapsed - last_progress >= idle.?) {
                reason = .idle;
            } else if (elapsed >= deadline) {
                if (counter != null and checkpoint != null and checkpoint.? < counter.?) {
                    deadline = @min(max_secs, elapsed + secs);
                    checkpoint = counter;
                    extensions += 1;
                } else reason = .timeout;
            }
        }
        if (reason) |outcome| {
            const why = @tagName(outcome);
            const tail_log = log[log.len -| WAIT_DIAG_BYTES..];
            const tail_text = try last_lines(ev.arena, tail_log, WAIT_DIAG_LINES);
            const exit_value = try get_field(ev, job, "exit");
            const out = try new_table(ev);
            try put(ev, out, "found", bool_value(outcome == .matched));
            try put_text(ev, out, "reason", why);
            try put(ev, out, "seconds", num_value(elapsed));
            if (line) |l| try put_text(ev, out, "line", l);
            try put_text(ev, out, "tail", tail_text);
            try put(ev, out, "job", id);
            try put(ev, out, "producer_state", try get_field(ev, job, "state"));
            try put(ev, out, "exit", exit_value);
            if (counter) |n| try put(ev, out, "counter", value.int_value(n));
            try put(ev, out, "last_progress_seconds", num_value(last_progress));
            try put(ev, out, "extensions", value.int_value(extensions));
            try put(ev, out, "max_seconds", num_value(max_secs));
            if (failure) |x| try put_text(ev, out, "evidence", x);
            try put(ev, out, "window_bytes", value.int_value(WAIT_WINDOW_BYTES));
            var text: std.ArrayList(u8) = .empty;
            try text.print(
                ev.arena,
                "wait_for: {s} after {d} s (job {s}, {s}, exit {s}; {d} extensions)",
                .{
                    why,
                    elapsed,
                    try tostring(ev, id),
                    try tostring(ev, try get_field(ev, job, "state")),
                    try tostring(ev, exit_value),
                    extensions,
                },
            );
            if (tail_text.len > 0) try text.print(ev.arena, "\n{s}", .{tail_text});
            try put_text(ev, out, "text", text.items);
            return lib.ret1(ev, text_result(ev, out));
        }
        var delay = @min(@min(@min(every, WAIT_POLL_MAX), deadline - elapsed), max_secs - elapsed);
        if (idle) |x| delay = @min(delay, x - (elapsed - last_progress));
        job = try job_status(c, id, @max(0, delay));
    }
}

/// bash{job=, wait=, status_only=true}: the job's state; it stays the job's owner's to read.
fn job_status(c: Call, id: Value, wait: ?f64) LuaFailure!Value {
    const ev = c.ev;
    const bash_args = try new_table(ev);
    try put(ev, bash_args, "job", id);
    if (wait) |s| try put(ev, bash_args, "wait", num_value(s));
    try put(ev, bash_args, "status_only", value.TRUE);
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    // A refused status read (an unknown job) fails with the tool's own text.
    if (try job_state_or_null(c, r) == null) {
        const refusal = either(try get_field(ev, r, "text"), try get_field(ev, r, "state"));
        return c.fail(try tostring(ev, refusal));
    }
    return r;
}

/// An ended job with a nonzero exit failed.
fn job_state_or_null(c: Call, job: Value) LuaFailure!?JobState {
    const state = job_state(
        try text_of(c.ev, try get_field(c.ev, job, "state")),
    ) orelse return null;
    if (state != .exited) return state;
    const exit = try get_field(c.ev, job, "exit");
    return if (exit.kind == .int and exit.u.i != 0) .failed else .exited;
}

fn job_state_of(c: Call, job: Value) LuaFailure!JobState {
    return try job_state_or_null(c, job) orelse c.failf(
        "wait_for: unsupported producer state {s}",
        .{try tostring(c.ev, try get_field(c.ev, job, "state"))},
    );
}

/// The seconds from the first status of the wait to this one, by the job's own clock.
fn seconds_since(c: Call, job: Value, start_ms: f64) LuaFailure!f64 {
    const ms = number_of(try get_field(c.ev, job, "ms")) orelse return c.fail(
        "wait_for: the job's status has no ms",
    );
    return (ms - start_ms) / std.time.ms_per_s;
}

/// The last WAIT_WINDOW_BYTES of the log at `path` (a shell word). A cut first line is dropped.
fn job_log(c: Call, path: []const u8, max_secs: f64, elapsed: f64) LuaFailure![]const u8 {
    const ev = c.ev;
    // FIFOs, devices and folders are refused; the time limit also bounds a race after the test.
    const command = try ev.arena.print(
        "if [ -e {s} ] && [ ! -f {s} ]; then echo \"wait_for: log is not a regular file\" >&2; " ++
            "exit 2; fi; if [ -f {s} ]; then tail -c {d} -- {s}; fi",
        .{ path, path, path, WAIT_WINDOW_BYTES + 1, path },
    );
    const timeout = @max(
        WAIT_MIN_SNAPSHOT_SECONDS,
        @min(WAIT_SNAPSHOT_SECONDS, max_secs - elapsed),
    );
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command);
    try put(ev, bash_args, "timeout", num_value(timeout));
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const exit = try get_field(ev, r, "exit");
    if (exit.kind != .int or exit.u.i != 0) return c.failf(
        "wait_for: cannot read producer log: {s}",
        .{try text_of(ev, try get_field(ev, r, "text"))},
    );
    var log = try text_of(ev, either(try get_field(ev, r, "output"), try get_field(ev, r, "text")));
    const spill = try get_field(ev, r, "spill");
    if (spill.kind == .string) {
        const file = try c.context.read_file(ev, try text_of(ev, spill));
        if (file.err.len == 0 and !file.binary) log = file.content;
    }
    if (log.len > WAIT_WINDOW_BYTES) {
        log = log[log.len -| WAIT_WINDOW_BYTES..];
        const nl = std.mem.findScalar(u8, log, '\n') orelse log.len -| 1;
        log = log[@min(nl + 1, log.len)..];
    }
    return log;
}

/// re.find(subject, pattern) found a match.
fn regex_find(c: Call, subject: []const u8, pattern: []const u8) LuaFailure![]const Value {
    const ev = c.ev;
    if (c.context.re_find.kind == .nil) return c.fail(
        "wait_for: regex=true and progress need re.find",
    );
    const subject_value = try value.str_copy(&ev.o, ev.arena, subject);
    const pattern_value = try value.str_copy(&ev.o, ev.arena, pattern);
    return eval.call_value(ev, c.context.re_find, &.{ subject_value, pattern_value });
}

fn holds(c: Call, line: []const u8, pattern: []const u8, regex: bool) LuaFailure!bool {
    if (!regex) return std.mem.find(u8, line, pattern) != null;
    const found = try regex_find(c, line, pattern);
    return found.len > 0 and found[0].kind != .nil;
}

/// The counter that the progress regex captures in a line; null: no match.
fn progress_of(c: Call, line: []const u8, pattern: []const u8) LuaFailure!?i64 {
    const found = try regex_find(c, line, pattern);
    if (found.len == 0 or found[0].kind == .nil) return null;
    const capture = if (found.len > 2 and found[2].kind == .string) try text_of(
        c.ev,
        found[2],
    ) else "";
    const bad = "wait_for: progress must capture a nonnegative integer counter";
    if (capture.len == 0) return c.fail(bad);
    for (capture) |ch| {
        if (!std.ascii.isDigit(ch)) return c.fail(bad);
    }
    return std.fmt.parseInt(i64, capture, 10) catch c.fail(bad);
}

/// One row of ps: pid, ppid, elapsed time, resident KB and the command.
const ProcRow = struct { pid: u64, ppid: u64, etime: []const u8, rss: u64, command: []const u8 };

/// "  PID  PPID  ETIME  RSS  COMMAND", or null.
fn proc_row(line: []const u8) ?ProcRow {
    var at_byte: usize = 0;
    const pid = proc_field(line, &at_byte, true) orelse return null;
    const ppid = proc_field(line, &at_byte, true) orelse return null;
    const etime = proc_field(line, &at_byte, false) orelse return null;
    const rss = proc_field(line, &at_byte, true) orelse return null;
    const start = at_byte;
    while (at_byte < line.len and std.ascii.isWhitespace(line[at_byte])) at_byte += 1;
    if (at_byte == start) return null;
    return .{
        .pid = std.fmt.parseInt(u64, pid, 10) catch return null,
        .ppid = std.fmt.parseInt(u64, ppid, 10) catch return null,
        .etime = etime,
        .rss = std.fmt.parseInt(u64, rss, 10) catch return null,
        .command = line[at_byte..],
    };
}

/// The next field of a ps row after its spaces (the first field may have none before it).
fn proc_field(line: []const u8, at_byte: *usize, digits: bool) ?[]const u8 {
    const start = at_byte.*;
    while (at_byte.* < line.len and std.ascii.isWhitespace(line[at_byte.*])) at_byte.* += 1;
    if (start > 0 and at_byte.* == start) return null;
    const field_start = at_byte.*;
    while (at_byte.* < line.len and !std.ascii.isWhitespace(line[at_byte.*])) at_byte.* += 1;
    const field = line[field_start..at_byte.*];
    if (field.len == 0) return null;
    if (digits and !all_digits(field)) return null;
    return field;
}

/// procs{match, regex} or procs(text): the processes whose command holds the text.
fn lua_procs(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    var given = lib.arg(args, 0);
    if (given.kind == .string) {
        const t = try new_table(ev);
        try put(ev, t, "match", given);
        given = value.table_value(t);
    }
    var pattern = NIL;
    var regex = false;
    if (given.kind != .nil) {
        const t = try c.named(given);
        pattern = get(ev, t, "match");
        regex = value.truthy(get(ev, t, "regex"));
    }
    const pattern_text = try tostring(ev, pattern);
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", "ps -eo pid=,ppid=,etime=,rss=,args=");
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    if (!value.truthy(try get_field(ev, r, "ok"))) return c.failf("procs: {s}", .{output});
    const items = try new_list(ev);
    var count: usize = 0;
    var rows: std.ArrayList(u8) = .empty;
    try rows.appendSlice(ev.arena, "    pid    ppid      elapsed       rss  command");
    var it: LineIter = .{ .s = output };
    while (it.next()) |line| {
        const row = proc_row(line) orelse continue;
        if (count >= PROCS_MAX or std.mem.find(u8, row.command, "ps -eo pid=") != null) continue;
        var hit = pattern.kind == .nil;
        if (!hit and regex) {
            if (c.context.re_find.kind == .nil) return c.fail("procs: regex=true needs re.find");
            const command_value = try value.str_copy(&ev.o, ev.arena, row.command);
            const pattern_value = try value.str_copy(&ev.o, ev.arena, pattern_text);
            const found = try eval.call_value(
                ev,
                c.context.re_find,
                &.{ command_value, pattern_value },
            );
            hit = found.len > 0 and found[0].kind != .nil;
        }
        if (!hit and !regex) hit = std.mem.find(u8, row.command, pattern_text) != null;
        if (!hit) continue;
        const item = try new_table(ev);
        try put(ev, item, "pid", value.int_value(@intCast(row.pid)));
        try put(ev, item, "ppid", value.int_value(@intCast(row.ppid)));
        try put_text(ev, item, "etime", row.etime);
        try put(ev, item, "rss_kb", value.int_value(@intCast(row.rss)));
        try put_text(ev, item, "command", row.command);
        count += 1;
        try set_at(ev, items, @intCast(count), value.table_value(item));
        try rows.print(
            ev.arena,
            "\n{d:>7}{d:>8}{s:>13}{d:>9} KB  {s}",
            .{ row.pid, row.ppid, row.etime, row.rss, row.command },
        );
    }
    const out = try new_table(ev);
    try put(ev, out, "items", value.table_value(items));
    if (count == 0) {
        try put_text(ev, out, "text", try ev.arena.print("no process holds {s}", .{pattern_text}));
    } else {
        try put_text(ev, out, "text", rows.items);
    }
    return lib.ret1(ev, text_result(ev, out));
}

/// Bounded wait before remove{} hands a long removal back as a running bash job.
const REMOVE_WAIT_SECONDS: i64 = 30;
/// Bounded git worktree list output limits for remove{} target directory validation.
const WORKTREE_LIST_BYTES_MAX: usize = 256 * 1024;
const WORKTREE_LIST_LINES_MAX: u32 = 4096;
const WORKTREE_GIT_TIMEOUT_MS: i64 = 10_000;
/// Bounded cache name list length accepted by remove{caches=...}.
const REMOVE_CACHES_INPUT_MAX: i64 = 16;

fn lua_disk(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = lib.arg(args, 0);
    var dir_str: []const u8 = "";
    var floor_bytes_opt: ?u64 = null;
    if (given.kind != .nil) {
        const t = try c.named(given);
        const dir_v = get(ev, t, "dir");
        if (dir_v.kind != .nil) {
            if (dir_v.kind != .string) return c.fail("disk: dir must be a string");
            dir_str = value.as_str(&ev.o, dir_v);
        }
        const floor_v = get(ev, t, "floor");
        if (floor_v.kind != .nil) {
            floor_bytes_opt = switch (floor_v.kind) {
                .int => blk: {
                    if (floor_v.u.i < 0) return c.fail("disk: floor must be >= 0");
                    const n: u64 = @intCast(floor_v.u.i);
                    break :blk std.math.mul(u64, n, build_gate.GIB) catch std.math.maxInt(u64);
                },
                .float => blk: {
                    if (!std.math.isFinite(floor_v.u.f) or floor_v.u.f < 0) {
                        return c.fail("disk: floor must be >= 0");
                    }
                    const scaled = floor_v.u.f * @as(f64, @floatFromInt(build_gate.GIB));
                    if (scaled >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) {
                        break :blk std.math.maxInt(u64);
                    }
                    break :blk @intFromFloat(scaled);
                },
                else => return c.fail("disk: floor must be a number"),
            };
        }
    }
    if (dir_str.len == 0 and c.context.root.len == 0) {
        return c.fail("disk: workspace root is unavailable");
    }
    // Pass the raw dir to the gate once and use the exact path the gate evaluated (no second
    // tool_path trim, and no OS symlink-parent divergence on `link/..`).
    const raw_dir = if (dir_str.len > 0) dir_str else ".";
    const gate_args = try ev.arena.print("{{\"path\":{f}}}", .{std.json.fmt(raw_dir, .{})});
    const checked = try codemode.gate_check_path(ev, "ls", gate_args);
    if (checked.refused) |why| return eval.throw(ev, why);
    const resolved = if (checked.resolved_path.len > 0)
        checked.resolved_path
    else
        try platform_paths.tool_path(ev.arena, c.context.root, c.context.home_env, raw_dir);
    const free = build_gate.free_bytes(resolved) orelse
        return c.failf("disk: cannot stat {s}", .{if (dir_str.len > 0) dir_str else resolved});
    const build_floor = build_gate.FLOOR_BYTES_DEFAULT;
    if (floor_bytes_opt) |floor_bytes| {
        if (try build_gate.disk_floor_error(ev.arena, free, floor_bytes, build_floor)) |why| {
            return c.fail(why);
        }
    }
    const free_gib: i64 = @intCast(free / build_gate.GIB);
    const effective_floor = floor_bytes_opt orelse build_floor;
    const ok = free >= effective_floor;

    var cache_size: ?build_gate.DirSize = null;
    if (c.context.io) |io| {
        const cache_path = try std.fs.path.join(
            ev.arena,
            &.{ resolved, build_gate.CacheDir.zig_cache.dir_name() },
        );
        cache_size = build_gate.dir_size_bytes(io, cache_path, c.context.stop);
    }

    const out = try new_table(ev);
    try put(ev, out, "free_gib", value.int_value(free_gib));
    try put(ev, out, "ok", bool_value(ok));
    if (cache_size) |sz| {
        const kib: i64 = @intCast(std.math.divCeil(u64, sz.bytes, build_gate.KIB) catch 0);
        try put(ev, out, "cache_kib", value.int_value(kib));
        const human = try build_gate.format_bytes(ev.arena, sz.bytes);
        const msg = try ev.arena.print("{d} GiB free; .zig-cache {s}", .{ free_gib, human });
        try put_text(ev, out, "text", msg);
    } else {
        const msg = try ev.arena.print("{d} GiB free", .{free_gib});
        try put_text(ev, out, "text", msg);
    }
    return lib.ret1(ev, text_result(ev, out));
}

const STAT_USAGE = "stat{path=\"src/main.zig\"}";
const DISK_FREE_USAGE = "disk_free{path?=\".\"}";

/// The `path` of a facts helper's argument: `NAME{path=...}` or `NAME("...")`; "" when the
/// helper may go without one (`optional`).
fn facts_path(
    ev: *Eval,
    args: []const Value,
    usage: []const u8,
    optional: bool,
) LuaFailure![]const u8 {
    const given = lib.arg(args, 0);
    const path_value = switch (given.kind) {
        .string => given,
        .table => get(ev, given.u.t, "path"),
        .nil => NIL,
        else => return eval.throw(ev, try ev.arena.print("usage: {s}", .{usage})),
    };
    if (path_value.kind == .nil and optional) return "";
    if (path_value.kind != .string or path_value.n == 0) {
        return eval.throw(ev, try ev.arena.print("{s}: a path string is required", .{usage}));
    }
    return ev.arena.dupe(u8, value.as_str(&ev.o, path_value));
}

/// The path `tool_name` may open for `raw` after the policy gate: the gate's own path when it
/// gave one, else `raw` from the workspace root. A refusal ends the call.
fn facts_resolved(
    ev: *Eval,
    context: *const Context,
    tool_name: []const u8,
    raw: []const u8,
) LuaFailure![]const u8 {
    const gate_args = try ev.arena.print("{{\"path\":{f}}}", .{std.json.fmt(raw, .{})});
    const checked = try codemode.gate_check_path(ev, tool_name, gate_args);
    if (checked.refused) |why| return eval.throw(ev, why);
    if (checked.resolved_path.len > 0) return checked.resolved_path;
    return platform_paths.tool_path(ev.arena, context.root, context.home_env, raw);
}

fn int_of(n: i128) Value {
    return value.int_value(std.math.cast(i64, n) orelse std.math.maxInt(i64));
}

/// stat{path=...}: {path, exists, kind, size, mtime_ns, is_dir, is_file, text} of the path
/// itself (a link is not followed), after the read policy check. A missing path is
/// exists=false; a refused path raises.
fn lua_stat(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const context = context_of(ev, f);
    const raw = try facts_path(ev, args, STAT_USAGE, false);
    const io = context.io orelse return eval.throw(ev, "stat: no file access in this run");
    const checked = try facts_resolved(ev, context, "read", raw);
    const target = try stat_target(ev, context, io, raw, checked);
    const out = try new_table(ev);
    try put_text(ev, out, "path", raw);
    const info = std.Io.Dir.cwd().statFile(io, target, .{ .follow_symlinks = false }) catch |e|
        switch (e) {
            error.FileNotFound, error.NotDir => {
                try put(ev, out, "exists", bool_value(false));
                try put(ev, out, "is_dir", bool_value(false));
                try put(ev, out, "is_file", bool_value(false));
                try put_text(ev, out, "text", try ev.arena.print("{s}: no such path", .{raw}));
                return lib.ret1(ev, text_result(ev, out));
            },
            else => return eval.throw(
                ev,
                try ev.arena.print("stat({s}): {s}", .{ raw, @errorName(e) }),
            ),
        };
    const kind: []const u8 = switch (info.kind) {
        .file => "file",
        .directory => "dir",
        .sym_link => "symlink",
        else => "other",
    };
    try put(ev, out, "exists", bool_value(true));
    try put_text(ev, out, "kind", kind);
    try put(ev, out, "size", int_of(info.size));
    try put(ev, out, "mtime_ns", int_of(info.mtime.nanoseconds));
    try put(ev, out, "is_dir", bool_value(info.kind == .directory));
    try put(ev, out, "is_file", bool_value(info.kind == .file));
    const line = try ev.arena.print("{s}: {s}, {d} bytes", .{ raw, kind, info.size });
    try put_text(ev, out, "text", line);
    return lib.ret1(ev, text_result(ev, out));
}

/// The path `stat` looks at for `raw` after the read check gave `checked` (which follows links):
/// the real folder of its parent with its last name, so a link at the end is not followed. A
/// root, `.`, `..` or a trailing slash names a folder: `checked`. A missing parent: `checked`,
/// which is missing too.
fn stat_target(
    ev: *Eval,
    context: *const Context,
    io: std.Io,
    raw: []const u8,
    checked: []const u8,
) LuaFailure![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0 or std.fs.path.isSep(trimmed[trimmed.len - 1])) return checked;
    const lexical = try platform_paths.tool_path(ev.arena, context.root, context.home_env, raw);
    const parent = std.fs.path.dirname(lexical) orelse return checked;
    const leaf = std.fs.path.basename(lexical);
    // `.` and `..` resolve away: the last name given is not the last name of the path.
    const last = std.fs.path.basename(trimmed);
    if (leaf.len == 0 or !std.mem.eql(u8, last, leaf)) return checked;
    const real_parent = std.Io.Dir.realPathFileAbsoluteAlloc(io, parent, ev.arena) catch |e|
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return checked,
        };
    return std.fs.path.join(ev.arena, &.{ real_parent, leaf });
}

/// disk_free{path?}: {path, free_bytes, total_bytes, text} of the volume of `path` (the
/// workspace root by default), after the list policy check. POSIX statvfs only.
fn lua_disk_free(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const context = context_of(ev, f);
    const given = try facts_path(ev, args, DISK_FREE_USAGE, true);
    if (VolumeFacts == void) return eval.throw(ev, "disk_free: not supported on this system");
    if (given.len == 0 and context.root.len == 0) {
        return eval.throw(ev, "disk_free: workspace root is unavailable");
    }
    const raw = if (given.len > 0) given else ".";
    const resolved = try facts_resolved(ev, context, "ls", raw);
    const volume = volume_of(resolved) orelse
        return eval.throw(ev, try ev.arena.print("disk_free: cannot stat {s}", .{raw}));
    const out = try new_table(ev);
    try put_text(ev, out, "path", resolved);
    try put(ev, out, "free_bytes", int_of(volume.free));
    try put(ev, out, "total_bytes", int_of(volume.total));
    const line = try ev.arena.print(
        "{s}: {d} of {d} bytes free",
        .{ resolved, volume.free, volume.total },
    );
    try put_text(ev, out, "text", line);
    return lib.ret1(ev, text_result(ev, out));
}

const Volume = struct { free: u64, total: u64 };

/// The free (for the user) and total bytes of the volume of `path`; null: not measured.
fn volume_of(path: []const u8) ?Volume {
    if (VolumeFacts == void) return null;
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len == 0 or path.len > std.fs.max_path_bytes) return null;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    var facts: VolumeFacts = undefined;
    if (statvfs(buffer[0..path.len :0], &facts) != 0) return null;
    const max = std.math.maxInt(u64);
    // Some virtual file systems give no fragment size: the block size counts then.
    const unit: u64 = if (facts.frsize != 0) facts.frsize else facts.bsize;
    return .{
        .free = std.math.mul(u64, facts.bavail, unit) catch max,
        .total = std.math.mul(u64, facts.blocks, unit) catch max,
    };
}

/// The head of the C library's `struct statvfs`; `rest` covers the fields after it.
const VolumeFacts = switch (os_tag) {
    .linux => if (@sizeOf(c_ulong) == 8) extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: u64,
        bfree: u64,
        bavail: u64,
        rest: [16]u64,
    } else void,
    .macos => extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: c_uint,
        bfree: c_uint,
        bavail: c_uint,
        rest: [16]u64,
    },
    else => void,
};

extern "c" fn statvfs(path: [*:0]const u8, facts: *VolumeFacts) c_int;

const RemoveTarget = struct {
    cache: build_gate.CacheDir,
    path: []const u8,
    bytes: u64 = 0,
};

fn is_listed_worktree(
    io: std.Io,
    arena: Allocator,
    root_real: []const u8,
    dir_real: []const u8,
) Allocator.Error!bool {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(WORKTREE_GIT_TIMEOUT_MS),
        .clock = .awake,
    } };
    const res = std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", root_real, "worktree", "list", "--porcelain" },
        .stdout_limit = .limited(WORKTREE_LIST_BYTES_MAX),
        .stderr_limit = .limited(16 * 1024),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (!res.term.success()) return false;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    var count: u32 = 0;
    while (lines.next()) |raw| : (count += 1) {
        if (count >= WORKTREE_LIST_LINES_MAX) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "worktree ")) continue;
        const wt_raw = line["worktree ".len..];
        if (wt_raw.len == 0) continue;
        const wt_real = std.Io.Dir.cwd().realPathFileAlloc(io, wt_raw, arena) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        if (platform_paths.equal(.native, dir_real, wt_real)) return true;
    }
    return false;
}

fn format_remove_cmd(
    arena: Allocator,
    target_paths: []const []const u8,
) Allocator.Error![]const u8 {
    var cmd: std.ArrayList(u8) = .empty;
    try cmd.appendSlice(arena, "rm -rf --");
    for (target_paths) |p| {
        try cmd.append(arena, ' ');
        try cmd.appendSlice(arena, try quote(arena, p));
    }
    return cmd.items;
}

fn lua_remove(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = lib.arg(args, 0);
    var dir_str: []const u8 = "";
    var requested: [3]build_gate.CacheDir = .{ .zig_cache, .zig_out, .zig_pkg };
    var req_len: usize = 2;

    if (given.kind != .nil) {
        const t = try c.named(given);
        const dir_v = get(ev, t, "dir");
        if (dir_v.kind != .nil) {
            if (dir_v.kind != .string) return c.fail("remove: dir must be a string");
            dir_str = value.as_str(&ev.o, dir_v);
        }
        const caches_v = get(ev, t, "caches");
        if (caches_v.kind != .nil) {
            if (!is_table(ev, caches_v)) {
                return c.fail("remove: caches must be a list of .zig-cache, zig-out or zig-pkg");
            }
            const n = value.raw_len(&ev.o, caches_v.u.t);
            if (n < 1 or n > REMOVE_CACHES_INPUT_MAX) {
                return c.fail(
                    "remove: caches must be a non-empty list of .zig-cache, zig-out or zig-pkg",
                );
            }
            var seen: std.EnumSet(build_gate.CacheDir) = .empty;
            req_len = 0;
            var i: i64 = 1;
            while (i <= n) : (i += 1) {
                const item = at(ev, caches_v.u.t, i);
                if (item.kind != .string) return c.fail("remove: cache name must be a string");
                const raw_name = value.as_str(&ev.o, item);
                const parsed = build_gate.CacheDir.parse(raw_name) orelse return c.failf(
                    "remove: unknown cache \"{s}\" (expected .zig-cache, zig-out or zig-pkg)",
                    .{raw_name},
                );
                if (!seen.contains(parsed)) {
                    seen.insert(parsed);
                    requested[req_len] = parsed;
                    req_len += 1;
                }
            }
        }
    }

    if (c.context.root.len == 0) return c.fail("remove: workspace root is unavailable");
    const io = c.context.io orelse return c.fail("remove: filesystem access is unavailable");

    // Read-scope admission on the raw dir once before inspecting or walking targets, using the
    // exact path the gate evaluated so tool_path is never applied twice.
    const raw_dir = if (dir_str.len > 0) dir_str else ".";
    const ls_args = try ev.arena.print("{{\"path\":{f}}}", .{std.json.fmt(raw_dir, .{})});
    const checked = try codemode.gate_check_path(ev, "ls", ls_args);
    if (checked.refused) |why| return eval.throw(ev, why);

    // 1. Validate dir against project root or git worktree list (by real path).
    const root_real = std.Io.Dir.cwd().realPathFileAlloc(io, c.context.root, ev.arena) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("remove: workspace root is unavailable"),
        };
    const dir_display = if (dir_str.len > 0) dir_str else root_real;
    const dir_real = if (dir_str.len == 0) root_real else blk: {
        const candidate = if (checked.resolved_path.len > 0)
            checked.resolved_path
        else
            try platform_paths.tool_path(ev.arena, c.context.root, c.context.home_env, dir_str);
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, candidate, ev.arena) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return c.failf(
                    "remove: {s} is not the project or one of its worktrees",
                    .{dir_display},
                ),
            };
        const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch
            return c.failf(
                "remove: {s} is not the project or one of its worktrees",
                .{dir_display},
            );
        if (st.kind != .directory) return c.failf(
            "remove: {s} is not the project or one of its worktrees",
            .{dir_display},
        );
        if (!platform_paths.equal(.native, real, root_real)) {
            if (!try is_listed_worktree(io, ev.arena, root_real, real)) {
                return c.failf(
                    "remove: {s} is not the project or one of its worktrees",
                    .{dir_display},
                );
            }
        }
        break :blk real;
    };

    // 2. lstat each target: a symlink or non-folder is refused, never followed.
    var existing: [3]RemoveTarget = undefined;
    var ex_len: usize = 0;
    var all_paths: [3][]const u8 = undefined;
    for (requested[0..req_len], 0..) |cache, idx| {
        const target_path = try std.fs.path.join(ev.arena, &.{ dir_real, cache.dir_name() });
        all_paths[idx] = target_path;
        const st = std.Io.Dir.cwd().statFile(
            io,
            target_path,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return c.failf("remove: cannot inspect {s}: {t}", .{ cache.dir_name(), err }),
        };
        if (st.kind == .sym_link) {
            return c.failf("remove: {s} is a symbolic link, not a folder", .{cache.dir_name()});
        }
        if (st.kind != .directory) {
            return c.failf("remove: {s} is not a folder", .{cache.dir_name()});
        }
        existing[ex_len] = .{ .cache = cache, .path = target_path };
        ex_len += 1;
    }

    // 3 & 4. Admission through bash policy on the equivalent `rm -rf -- ...` command.
    if (ex_len == 0) {
        const rm_cmd = try format_remove_cmd(ev.arena, all_paths[0..req_len]);
        const bash_json = try ev.arena.print("{{\"command\":{f}}}", .{std.json.fmt(rm_cmd, .{})});
        if (try codemode.gate_check(ev, "bash", bash_json)) |why| return eval.throw(ev, why);

        const out = try new_table(ev);
        try put(ev, out, "removed", value.table_value(try new_list(ev)));
        try put(ev, out, "ok", value.TRUE);
        if (build_gate.free_bytes(dir_real)) |free| {
            try put(ev, out, "free_gib", value.int_value(@intCast(free / build_gate.GIB)));
        }
        try put_text(ev, out, "text", "nothing to remove");
        return lib.ret1(ev, text_result(ev, out));
    }

    var ex_paths: [3][]const u8 = undefined;
    for (existing[0..ex_len], 0..) |*item, idx| {
        ex_paths[idx] = item.path;
        if (build_gate.dir_size_bytes(io, item.path, c.context.stop)) |sz| {
            item.bytes = sz.bytes;
        }
    }
    const rm_cmd = try format_remove_cmd(ev.arena, ex_paths[0..ex_len]);

    // Execute via tools.bash (background=true, then wait up to 30 s) so admission,
    // policy/bash.zig file_actions + rm_lock, role rules, sandbox and job promotion apply.
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", rm_cmd);
    try put(ev, bash_args, "background", value.TRUE);
    const b = try c.call_tool("bash", value.table_value(bash_args), true);
    const job_id = try get_field(ev, b, "job");
    if (!value.truthy(job_id)) {
        const why = try text_of(ev, try get_field(ev, b, "text"));
        return eval.throw(ev, why);
    }
    const poll_args = try new_table(ev);
    try put(ev, poll_args, "job", job_id);
    try put(ev, poll_args, "wait", value.int_value(REMOVE_WAIT_SECONDS));
    const w = try c.call_tool("bash", value.table_value(poll_args), true);
    const state_s = try text_of(ev, try get_field(ev, w, "state"));
    if (run_state(state_s) == .running) {
        var names: std.ArrayList(u8) = .empty;
        for (existing[0..ex_len], 0..) |item, idx| {
            if (idx > 0) try names.appendSlice(ev.arena, ", ");
            try names.appendSlice(ev.arena, item.cache.dir_name());
        }
        const id_text = try tostring(ev, job_id);
        const msg = try ev.arena.print("removing {s}: job {s}", .{ names.items, id_text });
        const out = try new_table(ev);
        try put(ev, out, "removed", value.table_value(try new_list(ev)));
        try put(ev, out, "job", job_id);
        try put_text(ev, out, "state", "running");
        try put_text(ev, out, "text", msg);
        return lib.ret1(ev, text_result(ev, out));
    }
    if (!value.truthy(try get_field(ev, w, "ok"))) {
        const why = try text_of(ev, try get_field(ev, w, "text"));
        return c.failf("remove: {s}", .{why});
    }

    const removed_list = try new_list(ev);
    var summary: std.ArrayList(u8) = .empty;
    try summary.appendSlice(ev.arena, "removed ");
    for (existing[0..ex_len], 0..) |item, idx| {
        try set_at(
            ev,
            removed_list,
            @intCast(idx + 1),
            try value.str_copy(&ev.o, ev.arena, item.cache.dir_name()),
        );
        if (idx > 0) try summary.appendSlice(ev.arena, ", ");
        const human = try build_gate.format_bytes(ev.arena, item.bytes);
        try summary.print(ev.arena, "{s} ({s})", .{ item.cache.dir_name(), human });
    }
    const out = try new_table(ev);
    try put(ev, out, "removed", value.table_value(removed_list));
    try put(ev, out, "ok", value.TRUE);
    if (build_gate.free_bytes(dir_real)) |free| {
        const free_gib: i64 = @intCast(free / build_gate.GIB);
        try put(ev, out, "free_gib", value.int_value(free_gib));
        try summary.print(ev.arena, "; {d} GiB free", .{free_gib});
    }
    try put_text(ev, out, "text", summary.items);
    return lib.ret1(ev, text_result(ev, out));
}

/// The argument table of a helper that also takes one value: a string as {[string_key] = v}, a
/// number as {[number_key] = v}, nil or false as {}; any other value as it is.
fn wrapped(
    ev: *Eval,
    given: Value,
    string_key: ?[]const u8,
    number_key: ?[]const u8,
) LuaFailure!Value {
    const key = switch (given.kind) {
        .string => string_key,
        .int, .float => number_key,
        .nil => return value.table_value(try new_table(ev)),
        .bool => if (value.truthy(given)) null else return value.table_value(try new_table(ev)),
        else => null,
    };
    const k = key orelse return given;
    const t = try new_table(ev);
    try put(ev, t, k, given);
    return value.table_value(t);
}

/// stacks{pid=N} (or stacks(N), stacks{N}): the stack of a running process that descends from
/// this server, read with the first stack tool there is (macOS sample; Linux eu-stack or gdb;
/// Python py-spy); another pid raises.
fn lua_stacks(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    var given = try wrapped(ev, lib.arg(args, 0), null, "pid");
    if (is_table(ev, given) and get(ev, given.u.t, "pid").kind == .nil and at(
        ev,
        given.u.t,
        1,
    ).kind != .nil) {
        const t = try new_table(ev);
        try put(ev, t, "pid", at(ev, given.u.t, 1));
        given = value.table_value(t);
    }
    const t = try c.named(given);
    const stack_args = try new_table(ev);
    try put(ev, stack_args, "pid", try c.required(t, "pid"));
    // The proc_stack tool reads the stack; its failure is the helper's.
    const r = try c.call_tool("proc_stack", value.table_value(stack_args), true);
    const text = try text_of(ev, try get_field(ev, r, "text"));
    if (!value.truthy(try get_field(ev, r, "ok"))) return c.fail(text);
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, text));
}

/// The git argument table with cwd= as dir= (when dir is not given) and show="REV" without
/// ":PATH" as rev= (when rev is not given); t itself when neither applies.
fn git_aliases(ev: *Eval, t: TableId) LuaFailure!TableId {
    const show = get(ev, t, "show");
    const cwd_as_dir = get(ev, t, "cwd").kind != .nil and get(ev, t, "dir").kind == .nil;
    const show_as_rev = show.kind == .string and std.mem.findScalar(
        u8,
        value.as_str(&ev.o, show),
        ':',
    ) == null and get(ev, t, "rev").kind == .nil;
    if (!cwd_as_dir and !show_as_rev) return t;
    const copy = try new_table(ev);
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        var k = next.k;
        if (k.kind == .string) {
            const field = std.meta.stringToEnum(GitAlias, value.as_str(&ev.o, k));
            if (field) |known| switch (known) {
                .cwd => if (cwd_as_dir) {
                    k = try value.str_copy(&ev.o, ev.arena, "dir");
                },
                .show => if (show_as_rev) {
                    k = try value.str_copy(&ev.o, ev.arena, "rev");
                },
            };
        }
        try value.raw_set(&ev.o, ev.arena, copy, k, next.v);
    }
    return copy;
}

fn git_flag(ev: *Eval, t: TableId, field: []const u8) bool {
    const item = get(ev, t, field);
    return item.kind == .bool and value.truthy(item);
}

/// A whole number field of git, or its default when the field is not numeric.
fn git_count(c: Call, t: TableId, field: []const u8, default: i64) LuaFailure!i64 {
    const v = get(c.ev, t, field);
    return switch (v.kind) {
        .nil => default,
        .int => if (v.u.i >= 0 and v.u.i <= 100_000) v.u.i else c.failf(
            "{s}: {s} is a whole number",
            .{ c.name(), field },
        ),
        .float => if (std.math.isFinite(v.u.f) and v.u.f >= 0 and v.u.f <= 100_000)
            @intFromFloat(v.u.f)
        else
            c.failf("{s}: {s} is a whole number", .{ c.name(), field }),
        else => default,
    };
}

/// Refuses a git call with a field outside `allowed`: show= and blame= read one file and take
/// no field of the other forms.
fn git_alone(c: Call, t: TableId, allowed: []const []const u8, what: []const u8) LuaFailure!void {
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&c.ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const name = value.as_str(&c.ev.o, next.k);
        if (contains(allowed, name)) continue;
        return c.failf("git: {s} (got {s})", .{ what, name });
    }
}

const git_report = @import("git_report.zig");
const git_run = @import("../git/run.zig");
const codemode = @import("codemode.zig");
const decl_lines = @import("decl_lines.zig");

const git_audit = @import("git_audit.zig");
const git_symbols = @import("git_symbols.zig");
const GitFinder = @import("../scout/finder.zig");
const GitHunk = git_audit.Hunk;

const GitHunkOptions = struct {
    names: []const []const u8 = &.{},
    full_patch: []const u8 = "",
};

/// Keep whole hunks. Only the header and body take part in a literal search.
fn git_hunks(c: Call, patch: []const u8, options: GitHunkOptions) LuaFailure![]const GitHunk {
    if (patch.len > git_report.BYTES_MAX or
        std.mem.count(u8, std.mem.trim(u8, patch, "\n"), "\n") >= git_report.PATCH_LINES_MAX)
    {
        return c.failf("{s}: incomplete git report", .{c.name()});
    }
    var out: std.ArrayList(GitHunk) = .empty;
    const finder = c.context.git_finder;
    var heads: git_symbols.HeadLookup = if (finder != null)
        try .init(c.ev.arena, options.full_patch)
    else
        .{};
    var lines: LineIter = .{ .s = patch };
    var path: []const u8 = "";
    var head: []const u8 = "";
    var body: usize = 0;
    while (lines.next_range()) |span| {
        const line = patch[span.start..span.end];
        const file = std.mem.startsWith(u8, line, "diff --git ");
        const hunk = std.mem.startsWith(u8, line, "@@");
        if (file or hunk) {
            if (head.len > 0) {
                const text = std.mem.trimEnd(u8, patch[body..span.start], "\n");
                if (finder) |find| head = try heads.head(c.ev.arena, find, head, text);
                if (git_hunk_matches(head, text, options.names)) {
                    try out.append(c.ev.arena, .{ .path = path, .head = head, .text = text });
                }
            }
            head = if (hunk) line else "";
            body = lines.pos;
            if (file) {
                heads.select(line["diff --git ".len..]);
                path = "";
            }
        } else if (head.len == 0) {
            if (std.mem.startsWith(u8, line, "index ")) heads.check_index(line);
            if (std.mem.startsWith(u8, line, "+++ b/") or
                std.mem.startsWith(u8, line, "--- a/")) path = line[6..];
        }
    }
    if (head.len > 0) {
        const text = std.mem.trimEnd(u8, patch[body..], "\n");
        if (finder) |find| head = try heads.head(c.ev.arena, find, head, text);
        if (git_hunk_matches(head, text, options.names)) {
            try out.append(c.ev.arena, .{ .path = path, .head = head, .text = text });
        }
    }
    return out.items;
}

fn git_hunk_matches(head: []const u8, body: []const u8, names: []const []const u8) bool {
    if (names.len == 0) return true;
    for (names) |name| {
        if (name.len == 0) continue;
        if (std.mem.find(u8, head, name) != null) return true;
        if (std.mem.find(u8, body, name) != null) return true;
    }
    return false;
}

fn git_hunk_text(
    arena: Allocator,
    text: []const u8,
    hunks: []const GitHunk,
    names: []const []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, std.mem.trimEnd(u8, text, "\n"));
    try out.appendSlice(arena, "\nhunks");
    if (names.len > 0) try out.print(arena, " with {s}", .{try std.mem.join(arena, " | ", names)});
    try out.print(arena, ": {d}", .{hunks.len});
    for (hunks) |hunk| {
        try out.print(arena, "\n{s} {s}", .{ hunk.path, hunk.head });
        if (hunk.text.len > 0) try out.print(arena, "\n{s}", .{hunk.text});
    }
    return out.items;
}

fn git_section(c: Call, out: TableId, name: []const u8, items: TableId) LuaFailure!TableId {
    const ev = c.ev;
    const section = try new_table(ev);
    try put(ev, section, "items", value.table_value(items));
    try put(ev, out, name, value.table_value(section));
    return section;
}

fn git_number(c: Call, s: []const u8) LuaFailure!Value {
    const n = std.fmt.parseInt(u32, s, 10) catch return git_incomplete(c);
    return value.int_value(n);
}

fn git_incomplete(c: Call) LuaFailure {
    return c.failf("{s}: incomplete git report", .{c.name()});
}

const GitRows = struct {
    status: []const u8,
    log: []const u8,
    file_log: ?git_report.CommitLog = null,
    diff: []const u8,
    check: []const u8,
};

fn git_data_rows(c: Call, out: TableId, rows: GitRows, from: []const u8, log: i64) LuaFailure!void {
    const ev = c.ev;
    const status_items = try new_list(ev);
    var status: LineIter = .{ .s = rows.status };
    var status_count: i64 = 0;
    while (status.next()) |line| {
        if (line.len == 0) continue;
        if (line.len < 4) return git_incomplete(c);
        const row = try new_table(ev);
        try put_text(ev, row, "code", std.mem.trim(u8, line[0..2], " "));
        try put_text(ev, row, "path", line[3..]);
        status_count += 1;
        try set_at(ev, status_items, status_count, value.table_value(row));
    }
    const status_result = try git_section(c, out, "status", status_items);
    try put(ev, status_result, "total", value.int_value(status_count));

    try git_data_log(c, out, rows, log);

    try git_data_diff(c, out, rows.diff, from);
    const check_rows = try new_list(ev);
    var check = std.mem.tokenizeScalar(u8, rows.check, '\n');
    var check_count: i64 = 0;
    while (check.next()) |line| {
        if (std.mem.findScalar(u8, " +-", line[0]) != null) continue;
        check_count += 1;
        try set_at(ev, check_rows, check_count, try value.str_copy(&ev.o, ev.arena, line));
    }
    const check_result = try git_section(c, out, "check", check_rows);
    try put(ev, check_result, "total", value.int_value(check_count));
}

fn git_data_log(c: Call, out: TableId, rows: GitRows, limit: i64) LuaFailure!void {
    const ev = c.ev;
    const items = try new_list(ev);
    var more = false;
    if (rows.file_log) |log| {
        more = log.more;
        for (log.commits, 1..) |*commit, i| {
            const row = try git_commit_row(ev, commit.hash, commit.subject, .{
                .files = commit.files[0..@min(git_report.FILES_MAX, commit.total_files)],
                .total = commit.total_files,
            });
            try set_at(ev, items, @intCast(i), value.table_value(row));
        }
    } else {
        var commits = std.mem.tokenizeScalar(u8, rows.log, '\n');
        var count: i64 = 0;
        while (commits.next()) |line| {
            if (count == limit) {
                more = true;
                break;
            }
            const hash, const subject = std.mem.cutScalar(u8, line, '\t') orelse
                return git_incomplete(c);
            const row = try git_commit_row(ev, hash, subject, .{});
            count += 1;
            try set_at(ev, items, count, value.table_value(row));
        }
    }
    const section = try git_section(c, out, "log", items);
    try put(ev, section, "more", bool_value(more));
}

fn git_commit_row(
    ev: *Eval,
    hash: []const u8,
    subject: []const u8,
    paths: struct { files: []const []const u8 = &.{}, total: u32 = 0 },
) LuaFailure!TableId {
    const row = try new_table(ev);
    try put_text(ev, row, "hash", hash);
    try put_text(ev, row, "subject", subject);
    const files = try new_list(ev);
    for (paths.files, 1..) |path, i| {
        try set_at(ev, files, @intCast(i), try value.str_copy(&ev.o, ev.arena, path));
    }
    try put(ev, row, "files", value.table_value(files));
    try put(ev, row, "total_files", value.int_value(paths.total));
    return row;
}

fn git_data_diff(c: Call, out: TableId, stats: []const u8, from: []const u8) LuaFailure!void {
    const ev = c.ev;
    const items = try new_list(ev);
    var files = std.mem.tokenizeScalar(u8, stats, '\n');
    var count: i64 = 0;
    var adds: i64 = 0;
    var dels: i64 = 0;
    while (files.next()) |line| {
        const a, const rest = std.mem.cutScalar(u8, line, '\t') orelse return git_incomplete(c);
        const d, const path = std.mem.cutScalar(u8, rest, '\t') orelse return git_incomplete(c);
        const row = try new_table(ev);
        const binary = std.mem.eql(u8, a, "-");
        const add = if (binary) value.int_value(0) else try git_number(c, a);
        const del = if (binary) value.int_value(0) else try git_number(c, d);
        adds += add.u.i;
        dels += del.u.i;
        try put_text(ev, row, "path", path);
        try put(ev, row, "add", add);
        try put(ev, row, "del", del);
        try put(ev, row, "binary", bool_value(binary));
        count += 1;
        try set_at(ev, items, count, value.table_value(row));
    }
    const section = try git_section(c, out, "diff", items);
    try put_text(ev, section, "from", from);
    try put(ev, section, "files", value.int_value(count));
    try put(ev, section, "add", value.int_value(adds));
    try put(ev, section, "del", value.int_value(dels));
}

fn git_data_hunks(c: Call, out: TableId, hunks: []const GitHunk) LuaFailure!void {
    const ev = c.ev;
    const items = try new_list(ev);
    var lines: i64 = 0;
    for (hunks, 1..) |hunk, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "path", hunk.path);
        try put_text(ev, row, "head", hunk.head);
        try put_text(ev, row, "text", hunk.text);
        try set_at(ev, items, @intCast(i), value.table_value(row));
        lines += @intCast(std.mem.count(u8, hunk.text, "\n") + @intFromBool(hunk.text.len > 0));
    }
    const section = try git_section(c, out, "hunks", items);
    try put(ev, section, "total", value.int_value(@intCast(hunks.len)));
    try put(ev, section, "shown", value.int_value(@intCast(hunks.len)));
    try put(ev, section, "lines", value.int_value(lines));
}

/// Collect delimited Git records, not the human-facing output of diff --stat. Keep all
/// commands in one public tool call so policy and the trace see the complete read.
fn git_worktree(
    arena: Allocator,
    g: []const u8,
    scope: []const u8,
    base: ?[]const u8,
    log: i64,
    context: i64,
    hunks: bool,
    files: bool,
    symbols: bool,
    upstream_counts: bool,
) Allocator.Error![]const u8 {
    var cmd: std.ArrayList(u8) = .empty;
    try cmd.print(
        arena,
        "{s} rev-parse --abbrev-ref HEAD && {s} rev-parse --short HEAD",
        .{ g, g },
    );
    if (base) |name| {
        const q = try quote(arena, name);
        try cmd.print(
            arena,
            " && {{ fork=$({s} merge-base -- {s} HEAD 2>/dev/null) || exit 123; }}" ++
                " && printf '%s\\n' \"$fork\" && {s} rev-list --left-right --count {s}...HEAD",
            .{ g, q, g, q },
        );
    } else if (upstream_counts) {
        try cmd.print(arena, " && {{ {s} rev-list --left-right --count '@{{upstream}}...HEAD'" ++
            " 2>/dev/null || :; }}", .{g});
    }
    const sep = git_report.NEXT;
    const diff = if (base != null) "\"$fork\"" else "HEAD";
    try cmd.print(
        arena,
        "{s}{s} status --porcelain=v1{s}" ++
            "{s}{s} log {s} -n {d}{s}{s}",
        .{
            sep,                                          g,     scope, sep, g, git_log_format(files), log,
            if (base != null) " \"$fork\"..HEAD" else "", scope,
        },
    );
    try cmd.print(
        arena,
        "{s}{s} diff --numstat {s}{s}" ++
            "{s}{{ {s} diff --check {s}{s} || test $? -eq 2; }}",
        .{ sep, g, diff, scope, sep, g, diff, scope },
    );
    if (symbols) try git_append_symbol_patch(arena, &cmd, g, "diff", diff, scope);
    if (hunks) {
        // Only a complete patch has the end record. A cut or a failed producer must not
        // look like an empty patch even when head exits successfully.
        try cmd.print(
            arena,
            "{s}{{ {s} diff --no-color --no-ext-diff --no-textconv -U{d} {s}{s}{s}; }}" ++
                " | head -n {d} | head -c {d}",
            .{
                sep,
                g,
                context,
                diff,
                scope,
                git_report.FINISH,
                git_report.PATCH_LINES_MAX + 2,
                git_report.BYTES_MAX + 1,
            },
        );
    } else try cmd.appendSlice(arena, git_report.FINISH);
    return cmd.items;
}

/// The shell command of a git call: show of a file, blame, one commit, a range, the work since
/// the fork point from base, or the uncommitted work; each read-only and bounded.
fn git_command(c: Call, t: TableId, filtered: bool) LuaFailure![]const u8 {
    const ev = c.ev;
    const arena = ev.arena;
    if (get(ev, t, "show").kind == .string) try git_alone(
        c,
        t,
        &.{ "show", "from", "dir", "symbols" },
        "show takes only from=, symbols= and dir=",
    );
    if (git_flag(ev, t, "audit") and get(ev, t, "rev").kind != .nil) return c.failf(
        "{s}: audit takes base= or nothing (the worktree), not rev=",
        .{c.name()},
    );
    const symbols = git_flag(ev, t, "symbols");
    const dir = get(ev, t, "dir");
    const g = if (dir.kind == .string) try arena.print(
        "git -C {s}",
        .{try quote(arena, value.as_str(&ev.o, dir))},
    ) else "git";
    var scope: std.ArrayList(u8) = .empty;
    const paths = get(ev, t, "paths");
    if (is_table(ev, paths)) {
        try scope.appendSlice(arena, " --");
        var i: i64 = 1;
        // A list has fewer than 2^31 entries: the loop ends at its first nil.
        while (at(ev, paths.u.t, i).kind == .string) : (i += 1) {
            try scope.print(
                arena,
                " {s}",
                .{try quote(arena, value.as_str(&ev.o, at(ev, paths.u.t, i)))},
            );
        }
    }
    if (git_flag(ev, t, "audit")) return git_audit_command(c, t, g, scope.items);
    try git_option_refs(c, t);
    const files = git_flag(ev, t, "files");
    if ((files or symbols) and scope.items.len == 0) try scope.appendSlice(arena, " --");
    const log = try git_log_limit(c, t, files);
    const context = try git_count(c, t, "context", 3);
    const hunks = git_flag(ev, t, "hunks") or filtered;
    const show = get(ev, t, "show");
    if (show.kind == .string) {
        const show_spec = value.as_str(&ev.o, show);
        const rev, const path = std.mem.cutScalar(u8, show_spec, ':') orelse .{ show_spec, "" };
        if (path.len == 0) return c.failf(
            "show {f}: give REV:PATH, as in show=\"HEAD~1:src/a.odin\"",
            .{std.json.fmt(show_spec, .{})},
        );
        try git_option_ref(c, rev);
        if (symbols) return git_show_symbols_command(c, g, value.as_str(&ev.o, show));
        const from = try git_count(c, t, "from", 1);
        if (c.helper == .git_data) {
            const spec = try quote(arena, value.as_str(&ev.o, show));
            return arena.print(
                "{s} cat-file -e {s} && {s} cat-file blob {s} | awk -v f={d} '" ++
                    "NR>=f && NR<f+400 {{printf \"%6d\\t%s\\n\", NR, $0}}; " ++
                    "END {{printf \"\\n__ymir_git_section__\\n%d\", NR}}'",
                .{ g, spec, g, spec, @max(1, from) },
            );
        }
        return arena.print(
            "{s} show {s} | awk -v f={d} 'NR>=f && NR<f+400 {{printf \"%6d\\t%s\\n\", NR, $0}}'",
            .{ g, try quote(arena, value.as_str(&ev.o, show)), from },
        );
    }
    var command: std.ArrayList(u8) = .empty;
    const rev = get(ev, t, "rev");
    const range = get(ev, t, "range");
    const base = get(ev, t, "base");
    var patch_of: []const u8 = undefined;
    var source: []const u8 = undefined;
    if (rev.kind == .string) {
        const r = try quote(arena, value.as_str(&ev.o, rev));
        try command.appendSlice(arena, try git_directory_check(ev, dir, g));
        try command.print(
            arena,
            "commit=$({s} rev-parse --verify --quiet --end-of-options" ++
                " {s}'^{{commit}}')" ++
                " || {{ code=$?; test \"$code\" -ne 1 || exit 122; exit \"$code\"; }}" ++
                "; {s} show --stat --format=medium \"$commit\"{s}",
            .{ g, r, g, scope.items },
        );
        source = "\"$commit\"";
        patch_of = try arena.print("{s} show -U{d} --format= \"$commit\"{s}", .{
            g, context, scope.items,
        });
    } else if (range.kind == .string) {
        const range_text = value.as_str(&ev.o, range);
        if (range_text.len > 0) {
            if (std.mem.find(u8, range_text, "..") == null) {
                return c.failf("range {s}: give A..B or A...B", .{try json.encode(ev, &.{range})});
            }
        }
        if ((files or symbols) and std.mem.startsWith(u8, range_text, "-")) {
            return c.failf("{s}: bad range", .{c.name()});
        }
        const r = try quote(arena, range_text);
        if (!files) try command.print(arena, "{s} log --oneline -n {d} {s}{s} && ", .{
            g, log, r, scope.items,
        });
        try command.print(arena, "{s} diff --stat {s}{s}", .{ g, r, scope.items });
        source = r;
        patch_of = try arena.print("{s} diff -U{d} {s}{s}", .{ g, context, r, scope.items });
    } else {
        const worktree = try git_worktree(
            arena,
            g,
            scope.items,
            if (base.kind == .string) value.as_str(&ev.o, base) else null,
            log + @as(i64, @intFromBool(c.helper == .git_data or files)),
            context,
            hunks,
            files,
            symbols,
            c.helper == .git_data,
        );
        if (dir.kind != .string) return worktree;
        return std.mem.concat(arena, u8, &.{ try git_directory_check(ev, dir, g), worktree });
    }
    if (c.helper == .git_data or files) {
        try git_history_records(arena, &command, .{
            .git = g,
            .source = source,
            .scope = scope.items,
            .single = rev.kind == .string,
            .log = log,
            .files = files,
        });
    }
    if (symbols) try git_append_symbol_patch(
        arena,
        &command,
        g,
        if (rev.kind == .string) "show --format= --diff-merges=first-parent" else "diff",
        source,
        scope.items,
    );
    if (c.helper == .git_data or filtered or files or symbols) {
        if (hunks) {
            try command.print(arena, "{s}{{ {s}{s}; }} | head -n {d} | head -c {d}", .{
                git_report.NEXT,
                patch_of,
                git_report.FINISH,
                git_report.PATCH_LINES_MAX + 2,
                git_report.BYTES_MAX + 1,
            });
        } else try command.appendSlice(arena, git_report.FINISH);
        return command.items;
    }
    if (hunks) try command.print(arena, " && {s} | head -n 2000", .{patch_of});
    return command.items;
}

/// Refuses a ref that git would read as an option, before any git runs: base, rev and both
/// ends of a range, in this order (an empty range end is HEAD).
fn git_option_refs(c: Call, t: TableId) LuaFailure!void {
    const ev = c.ev;
    for ([_][]const u8{ "base", "rev" }) |field| {
        const v = get(ev, t, field);
        if (v.kind == .string) try git_option_ref(c, value.as_str(&ev.o, v));
    }
    const range = get(ev, t, "range");
    if (range.kind != .string) return;
    const text = value.as_str(&ev.o, range);
    const from, const rest = std.mem.cut(u8, text, "..") orelse return;
    try git_option_ref(c, from);
    try git_option_ref(c, if (std.mem.startsWith(u8, rest, ".")) rest[1..] else rest);
}

fn git_option_ref(c: Call, ref: []const u8) LuaFailure!void {
    if (std.mem.startsWith(u8, ref, "-")) return c.failf("bad ref {f}", .{std.json.fmt(ref, .{})});
}

fn git_directory_check(ev: *Eval, dir: Value, g: []const u8) Allocator.Error![]const u8 {
    const arena = ev.arena;
    const dir_text = if (dir.kind == .string) value.as_str(&ev.o, dir) else ".";
    const location = if (std.fs.path.isAbsolute(dir_text))
        try quote(arena, dir_text)
    else if (dir.kind == .string)
        try arena.print("\"$PWD\"/{s}", .{try quote(arena, dir_text)})
    else
        "\"$PWD\"";
    return arena.print(
        "why=$(LC_ALL=C {s} rev-parse --git-dir 2>&1)" ++
            " || {{ code=$?; case \"$why\" in " ++
            "*'No such file or directory'|*'not a git repository'*)" ++
            " printf 'git status failed in %s (exit %s): not a git repository?'" ++
            " {s} \"$code\"; exit 121;;" ++
            " *) printf '%s' \"$why\"; exit \"$code\";; esac; }}; ",
        .{ g, location },
    );
}

fn git_append_symbol_patch(
    arena: Allocator,
    command: *std.ArrayList(u8),
    git: []const u8,
    diff: []const u8,
    from: []const u8,
    scope: []const u8,
) Allocator.Error!void {
    try command.print(arena, "{s}{s} {s} --no-color --no-ext-diff --no-textconv --no-renames " ++
        "--src-prefix=a/ --dst-prefix=b/ -U2147483647 {s}{s}", .{
        git_report.NEXT, git, diff, from, scope,
    });
}

fn git_show_symbols_command(c: Call, git: []const u8, spec: []const u8) LuaFailure![]const u8 {
    const rev, const path = std.mem.cutScalar(u8, spec, ':') orelse return git_incomplete(c);
    if (path.len == 0 or std.mem.startsWith(u8, rev, "-")) return git_incomplete(c);
    const revision = if (rev.len == 0) "HEAD" else rev;
    const object = try c.ev.arena.print("{s}:{s}", .{ revision, path });
    return c.ev.arena.print("{{ {s} cat-file blob {s}{s}; }} | head -c {d}", .{
        git, try quote(c.ev.arena, object), git_report.FINISH, git_report.BYTES_MAX + 1,
    });
}

fn git_audit_command(c: Call, t: TableId, g: []const u8, scoped: []const u8) LuaFailure![]const u8 {
    const ev = c.ev;
    const base = try text_of(ev, get(ev, t, "base"));
    const scope = if (scoped.len == 0) " --" else scoped;
    const sep = git_report.NEXT;
    const diff = "diff --no-color --no-ext-diff --no-textconv --no-renames";
    const from = if (base.len > 0) blk: {
        if (base[0] == '-') return c.failf("{s}: bad base", .{c.name()});
        break :blk try ev.arena.print("from=$({s} merge-base {s} HEAD)", .{
            g, try quote(ev.arena, base),
        });
    } else try ev.arena.print(
        "from=$({s} rev-parse --verify --quiet 'HEAD^{{commit}}' || printf '%s' '{s}')",
        .{ g, git_audit.EMPTY_TREE },
    );
    return ev.arena.print(
        "{s} && {s} rev-parse --show-toplevel" ++
            "{s}{s} {s} --name-only \"$from\"{s}" ++
            "{s}{s} ls-files --others --exclude-standard --full-name{s}" ++
            "{s}{{ {s} {s} -U0 \"$from\"{s}{s}; }} | head -n {d} | head -c {d}",
        .{
            from,              g,                              sep,                      g, diff, scope, sep, g, scope, sep, g, diff, scope,
            git_report.FINISH, git_report.PATCH_LINES_MAX + 2, git_report.BYTES_MAX + 1,
        },
    );
}

fn git_audit_answer(c: Call, output: []const u8, out: ?TableId) LuaFailure![]const u8 {
    const ev = c.ev;
    const end = "\n__ymir_git_end__";
    const complete = std.mem.trimEnd(u8, output, "\r\n");
    if (complete.len > git_report.BYTES_MAX) return git_incomplete(c);
    if (!std.mem.endsWith(u8, complete, end)) return git_incomplete(c);
    var sections = std.mem.splitSequence(u8, complete[0 .. complete.len - end.len], git_report.BREAK);
    const root = std.mem.trimEnd(u8, sections.next().?, "\r\n");
    const tracked = sections.next() orelse return git_incomplete(c);
    const untracked = sections.next() orelse return git_incomplete(c);
    const patch = sections.next() orelse return git_incomplete(c);
    if (sections.next() != null) return git_incomplete(c);
    var claims: []const []const u8 = &.{};
    if (c.context.coordination) |coord| {
        if (coord.claims) |load_claims| {
            claims = try load_claims(coord.context, ev.arena) orelse
                return c.failf("{s}: could not read claims", .{c.name()});
        }
    }
    const report = try git_audit.collect(ev.arena, try git_hunks(c, patch, .{}), .{
        .root = root,
        .tracked = tracked,
        .untracked = untracked,
        .claims = claims,
    });
    const items = if (out != null) try new_list(ev) else null;
    var text: std.ArrayList(u8) = .empty;
    for (report.items, 1..) |*item, i| {
        const kind = @tagName(item.kind);
        try text.print(ev.arena, "{s}:{d} {s}\n", .{ item.path, item.line, kind });
        if (items) |list| {
            const row = try new_table(ev);
            try put_text(ev, row, "path", item.path);
            try put(ev, row, "line", value.int_value(item.line));
            try put_text(ev, row, "kind", kind);
            try set_at(ev, list, @intCast(i), value.table_value(row));
        }
    }
    if (report.total > report.items.len) {
        try text.print(ev.arena, "… {d} more\n", .{report.total - report.items.len});
    }
    if (out) |table| {
        const section = try git_section(c, table, "audit", items.?);
        try put(ev, section, "total", value.int_value(report.total));
    }
    return text.items;
}

const GitHistory = struct {
    git: []const u8,
    source: []const u8,
    scope: []const u8,
    single: bool,
    log: i64,
    files: bool,
};

fn git_log_format(files: bool) []const u8 {
    return if (files) git_report.FILE_LOG_FORMAT else "--format='%h%x09%s'";
}

fn git_log_limit(c: Call, t: TableId, files: bool) LuaFailure!i64 {
    const limit = try git_count(c, t, "log", 5);
    if (!files) return limit;
    return if (limit == 0) 5 else @min(limit, git_report.LOG_MAX);
}

fn git_history_records(
    arena: Allocator,
    command: *std.ArrayList(u8),
    history: GitHistory,
) Allocator.Error!void {
    const g = history.git;
    const src = history.source;
    const scope = history.scope;
    const sep = git_report.NEXT;
    const diff = if (history.single) "show --format=" else "diff";
    if (history.single) {
        try command.print(arena, "{s}{s} show -s --format='%B' {s}", .{ sep, g, src });
    }
    if (history.single and history.files) {
        // A single revision shows its message and diff, not a commit list.
        try command.appendSlice(arena, sep ++ ":");
    } else {
        try command.print(arena, "{s}{s} log {s} -n {d} {s}{s}", .{
            sep,                                        g,   git_log_format(history.files),
            if (history.single) 1 else history.log + 1, src, scope,
        });
    }
    try command.print(arena, "{s}{s} {s} --numstat {s}{s}", .{ sep, g, diff, src, scope });
    try command.print(arena, "{s}{{ {s} {s} --check {s}{s} || test $? -eq 2; }}", .{
        sep, g, diff, src, scope,
    });
}

/// A git field that is a string; any other value is "".
fn git_text(ev: *Eval, t: TableId, name: []const u8) []const u8 {
    const v = get(ev, t, name);
    return if (v.kind == .string) value.as_str(&ev.o, v) else "";
}

/// A git field that is a number, cut to an integer; any other value is 0.
fn git_int(ev: *Eval, t: TableId, name: []const u8) i64 {
    const v = get(ev, t, name);
    return switch (v.kind) {
        .int => v.u.i,
        .float => if (std.math.isFinite(v.u.f) and @abs(v.u.f) < 1e15)
            @intFromFloat(v.u.f)
        else
            0,
        else => 0,
    };
}

/// The non-empty strings of a git list field: a list of strings or one string.
fn git_list(ev: *Eval, t: TableId, name: []const u8) LuaFailure![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try strings_into(ev, &all, get(ev, t, name));
    var count: usize = 0;
    for (all.items) |s| {
        if (s.len == 0) continue;
        all.items[count] = s;
        count += 1;
    }
    return all.items[0..count];
}

/// Every form but blame, audit and symbols: one call of the host tool git_state with the
/// checked fields. git{} gives the field text of its JSON result; git_data{} the decoded table.
fn git_tool(c: Call, t: TableId) LuaFailure![]const Value {
    const ev = c.ev;
    const r = try c.call_tool("git_state", value.table_value(t), true);
    const text = try text_of(ev, try get_field(ev, r, "text"));
    // The tool's refusal is the whole message: it takes no script position.
    if (!value.truthy(try get_field(ev, r, "ok"))) return eval.throw(ev, text);
    const decoded = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, text));
    if (!is_table(ev, decoded)) return lib.ret1(ev, decoded);
    // As every data helper: text() of the table shows its text.
    if (c.helper == .git_data) return lib.ret1(ev, text_result(ev, decoded.u.t));
    return lib.ret1(ev, try get_field(ev, decoded, "text"));
}

/// git{...} gives text; git_data{...} also exposes the report's records.
fn lua_git(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = try wrapped(ev, lib.arg(args, 0), null, null);
    const input = if (is_table(ev, given))
        value.table_value(try git_aliases(ev, given.u.t))
    else
        given;
    // Keep the legacy mode's field diagnostics unchanged.
    if (is_table(ev, input)) {
        const history = get(ev, input.u.t, "history");
        if (history.kind != .nil) {
            try git_alone(c, input.u.t, &.{ "history", "dir" }, "history takes no other field");
            if (!is_table(ev, history)) return c.fail("history: give {path, symbol, n?}");
            return git_symbol_history(c, input.u.t, history.u.t);
        }
    }
    const t = try c.named(input);
    var names: std.ArrayList([]const u8) = .empty;
    try strings_into(ev, &names, get(ev, t, "names"));
    var name_count: usize = 0;
    for (names.items) |name| {
        if (name.len == 0) continue;
        names.items[name_count] = name;
        name_count += 1;
    }
    names.items.len = name_count;
    const blame = get(ev, t, "blame");
    const show = get(ev, t, "show");
    if (show.kind == .string and !git_flag(ev, t, "symbols")) return git_tool(c, t);
    if (show.kind != .string and is_table(ev, blame)) {
        const args_json = try json.encode(ev, &.{value.table_value(t)});
        if (try codemode.git_gate(ev, args_json)) |why| return c.fail(why);
        try git_alone(c, t, &.{ "blame", "dir" }, "blame takes no other field");
        return git_blame(c, t, blame.u.t);
    }
    if (get(ev, t, "show").kind != .string and !git_flag(ev, t, "audit") and
        !git_flag(ev, t, "symbols"))
    {
        return git_tool(c, t);
    }
    const command = try git_command(c, t, names.items.len > 0);
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command);
    const r = try c.call_tool_with("bash", value.table_value(bash_args), .git_query);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    if (!value.truthy(try get_field(ev, r, "ok"))) {
        const exit = try get_field(ev, r, "exit");
        // Not an exit of git's own (a stop, a shell that ended) or a cut report: its text.
        if (exit.kind != .int or value.truthy(try get_field(ev, r, "killed")) or
            value.truthy(try get_field(ev, r, "shell_ended")) or
            (try get_field(ev, r, "spill")).kind == .string)
        {
            return c.fail(try text_of(ev, try get_field(ev, r, "text")));
        }
        const base = get(ev, t, "base");
        if (exit.u.i == 123 and base.kind == .string) {
            return c.failf("no fork point of {s} and HEAD (unknown ref?)", .{
                try json.encode(ev, &.{base}),
            });
        }
        if (exit.u.i == 121 and std.mem.startsWith(u8, output, "git status failed in ")) {
            return c.fail(std.mem.trimEnd(u8, output, "\r\n"));
        }
        const rev = get(ev, t, "rev");
        if (exit.u.i == 122 and rev.kind == .string) {
            if (std.mem.trim(u8, output, " \t\r\n").len == 0) {
                return c.failf("unknown commit {s}", .{try json.encode(ev, &.{rev})});
            }
        }
        return c.failf("{s}: {s}", .{ c.name(), output });
    }
    if ((try get_field(ev, r, "spill")).kind == .string) {
        return c.failf("{s}: incomplete git report", .{c.name()});
    }
    const out = if (c.helper == .git_data) try new_table(ev) else null;
    const report = try git_answer(c, t, output, names.items, out);
    if (out) |table| {
        try put_text(ev, table, "text", report);
        try put_text(ev, table, "command", command);
        return lib.ret1(ev, text_result(ev, table));
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, report));
}

/// `__call` metamethod on the global `git` table: strips `self` (`args[0]`) and delegates to
/// `lua_git` (or its `lua_entry` wrapper), keeping `git{...}` 100% backward compatible.
fn lua_git_call(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    const target = vals[0].u.func;
    const builtin = ev.o.natives.items(.builtin)[ev.o.native_index(@backingInt(target))];
    const forwarded = if (args.len > 0) args[1..] else &.{};
    return builtin(ev, forwarded, target);
}

/// Native typed `git.<verb>{...}` handler: validates fields & enums, enforces PolicyGate and
/// effect ordering for mutating verbs, executes git directly (no shell), and returns a structured
/// `text_result` table `{ok, exit, action, sha?, branch?, changed?, conflicts?, stdout, stderr}`.
fn lua_git_verb(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    const verb: git_ops.Verb = @fromBackingInt(@intCast(vals[0].u.i));
    const given = lib.arg(args, 0);
    const t: ?TableId = if (given.kind == .nil)
        null
    else if (is_table(ev, given))
        given.u.t
    else
        return eval.throw_at_caller(ev, try ev.arena.print(
            "Error: git.{s}: expected a table of named arguments.\nNext step: {s}",
            .{ verb.name(), verb.example_call() },
        ));

    if (t) |tbl| {
        try validate_git_verb_fields(ev, verb, tbl);
    }
    const input = try extract_git_op_input(ev, verb, t);
    const plan = switch (try git_ops.validate(ev.arena, input)) {
        .ok => |p| p,
        .err => |why| return eval.throw_at_caller(ev, why),
    };

    const gate_json = try encode_git_op_gate_json(ev, verb, t);
    if (try codemode.git_op_gate(ev, gate_json)) |why| return eval.throw(ev, why);

    var effect_idx: ?u32 = null;
    if (plan.mutating) {
        const full_name = try ev.arena.print("git.{s}", .{verb.name()});
        effect_idx = try codemode.before_git_effect(ev, full_name);
    }

    const git = switch (try codemode.git_direct_op(ev, input.dir, !plan.mutating)) {
        .git => |g| g,
        .refused => |why| {
            if (effect_idx) |idx| codemode.finish_git_effect(ev, idx, true);
            return eval.throw_at_caller(ev, why);
        },
    };

    const op_res = try git_ops.execute(ev.arena, git.io, git.env, git.dir, plan, input);
    if (effect_idx) |idx| codemode.finish_git_effect(ev, idx, !op_res.ok);

    const out = try build_git_op_result(ev, op_res);
    return lib.ret1(ev, text_result(ev, out));
}

fn validate_git_verb_fields(ev: *Eval, verb: git_ops.Verb, tbl: TableId) LuaFailure!void {
    const allowed = verb.allowed_fields();
    var key = NIL;
    while (value.table_next(&ev.o, tbl, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) {
            return eval.throw_at_caller(ev, try ev.arena.print(
                "Error: git.{s}: expected named fields, not positional arguments.\nNext step: {s}",
                .{ verb.name(), verb.example_call() },
            ));
        }
        const k = value.as_str(&ev.o, next.k);
        var found = false;
        for (allowed) |a| {
            if (std.mem.eql(u8, a, k)) {
                found = true;
                break;
            }
        }
        if (!found) {
            const valid_list = try std.mem.join(ev.arena, ", ", allowed);
            return eval.throw_at_caller(ev, try ev.arena.print(
                "Error: git.{s}: unknown field \"{s}\" (valid: {s}).\nNext step: {s}",
                .{ verb.name(), k, valid_list, verb.example_call() },
            ));
        }
    }
}

fn encode_git_op_gate_json(
    ev: *Eval,
    verb: git_ops.Verb,
    maybe_tbl: ?TableId,
) LuaFailure![]const u8 {
    const obj = try new_table(ev);
    try put_text(ev, obj, "verb", verb.name());
    if (maybe_tbl) |tbl| {
        var key = NIL;
        while (value.table_next(&ev.o, tbl, key)) |next| {
            if (next.k.kind == .nil) break;
            key = next.k;
            if (next.k.kind == .string and
                std.mem.eql(u8, value.as_str(&ev.o, next.k), "verb")) continue;
            try value.raw_set(&ev.o, ev.arena, obj, next.k, next.v);
        }
    }
    return json.encode(ev, &.{value.table_value(obj)});
}

fn git_op_str(
    ev: *Eval,
    verb: git_ops.Verb,
    tbl: TableId,
    field: []const u8,
) LuaFailure![]const u8 {
    const v = get(ev, tbl, field);
    if (v.kind == .nil) return "";
    if (v.kind != .string) {
        return eval.throw_at_caller(ev, try ev.arena.print(
            "Error: git.{s}: field \"{s}\" must be a string.\nNext step: {s}",
            .{ verb.name(), field, verb.example_call() },
        ));
    }
    return value.as_str(&ev.o, v);
}

fn git_op_bool(ev: *Eval, verb: git_ops.Verb, tbl: TableId, field: []const u8) LuaFailure!bool {
    const v = get(ev, tbl, field);
    if (v.kind == .nil) return false;
    if (v.kind != .bool) {
        return eval.throw_at_caller(ev, try ev.arena.print(
            "Error: git.{s}: field \"{s}\" must be a boolean.\nNext step: {s}",
            .{ verb.name(), field, verb.example_call() },
        ));
    }
    return v.u.b;
}

fn git_op_int(ev: *Eval, verb: git_ops.Verb, tbl: TableId, field: []const u8) LuaFailure!?i64 {
    const v = get(ev, tbl, field);
    if (v.kind == .nil) return null;
    if (v.kind == .int) return v.u.i;
    if (v.kind == .float and std.math.isFinite(v.u.f) and
        @floor(v.u.f) == v.u.f and @abs(v.u.f) < 1e15)
    {
        return @intFromFloat(v.u.f);
    }
    return eval.throw_at_caller(ev, try ev.arena.print(
        "Error: git.{s}: field \"{s}\" must be an integer.\nNext step: {s}",
        .{ verb.name(), field, verb.example_call() },
    ));
}

fn git_op_str_list(
    ev: *Eval,
    verb: git_ops.Verb,
    tbl: TableId,
    field: []const u8,
) LuaFailure![]const []const u8 {
    const v = get(ev, tbl, field);
    if (v.kind == .nil) return &.{};
    if (v.kind == .string) {
        const one = try ev.arena.alloc([]const u8, 1);
        one[0] = value.as_str(&ev.o, v);
        return one;
    }
    if (!is_table(ev, v)) {
        return eval.throw_at_caller(ev, try ev.arena.print(
            "Error: git.{s}: field \"{s}\" must be a list of strings.\nNext step: {s}",
            .{ verb.name(), field, verb.example_call() },
        ));
    }
    var out: std.ArrayList([]const u8) = .empty;
    var i: i64 = 1;
    while (true) : (i += 1) {
        const item = at(ev, v.u.t, i);
        if (item.kind == .nil) break;
        if (item.kind != .string) {
            return eval.throw_at_caller(ev, try ev.arena.print(
                "Error: git.{s}: every element of \"{s}\" must be a string.\nNext step: {s}",
                .{ verb.name(), field, verb.example_call() },
            ));
        }
        try out.append(ev.arena, value.as_str(&ev.o, item));
    }
    return out.items;
}

fn extract_git_op_input(
    ev: *Eval,
    verb: git_ops.Verb,
    maybe_tbl: ?TableId,
) LuaFailure!git_ops.Input {
    var in: git_ops.Input = .{ .verb = verb };
    const tbl = maybe_tbl orelse return in;
    in.dir = try git_op_str(ev, verb, tbl, "dir");
    in.paths = try git_op_str_list(ev, verb, tbl, "paths");
    in.names = try git_op_str_list(ev, verb, tbl, "names");
    in.base = try git_op_str(ev, verb, tbl, "base");
    in.rev = try git_op_str(ev, verb, tbl, "rev");
    in.revs = try git_op_str_list(ev, verb, tbl, "revs");
    in.range = try git_op_str(ev, verb, tbl, "range");
    in.ref = try git_op_str(ev, verb, tbl, "ref");
    in.spec = try git_op_str(ev, verb, tbl, "spec");
    in.path = try git_op_str(ev, verb, tbl, "path");
    in.source = try git_op_str(ev, verb, tbl, "source");
    in.destination = try git_op_str(ev, verb, tbl, "destination");
    in.onto = try git_op_str(ev, verb, tbl, "onto");
    in.branch = try git_op_str(ev, verb, tbl, "branch");
    in.name = try git_op_str(ev, verb, tbl, "name");
    in.new_name = try git_op_str(ev, verb, tbl, "new_name");
    in.start_point = try git_op_str(ev, verb, tbl, "start_point");
    in.target = try git_op_str(ev, verb, tbl, "target");
    in.remote = try git_op_str(ev, verb, tbl, "remote");
    in.refspec = try git_op_str(ev, verb, tbl, "refspec");
    in.pattern = try git_op_str(ev, verb, tbl, "pattern");
    in.message = try git_op_str(ev, verb, tbl, "message");
    in.mode = try git_op_str(ev, verb, tbl, "mode");
    in.action = try git_op_str(ev, verb, tbl, "action");
    in.staged = try git_op_bool(ev, verb, tbl, "staged");
    in.worktree = try git_op_bool(ev, verb, tbl, "worktree");
    in.hunks = try git_op_bool(ev, verb, tbl, "hunks");
    in.files = try git_op_bool(ev, verb, tbl, "files");
    in.short = try git_op_bool(ev, verb, tbl, "short");
    in.verify = try git_op_bool(ev, verb, tbl, "verify");
    in.abbrev_ref = try git_op_bool(ev, verb, tbl, "abbrev_ref");
    in.top_level = try git_op_bool(ev, verb, tbl, "top_level");
    in.all = try git_op_bool(ev, verb, tbl, "all");
    in.remotes = try git_op_bool(ev, verb, tbl, "remotes");
    in.update = try git_op_bool(ev, verb, tbl, "update");
    in.intent_to_add = try git_op_bool(ev, verb, tbl, "intent_to_add");
    in.amend = try git_op_bool(ev, verb, tbl, "amend");
    in.allow_empty = try git_op_bool(ev, verb, tbl, "allow_empty");
    in.no_commit = try git_op_bool(ev, verb, tbl, "no_commit");
    in.autostash = try git_op_bool(ev, verb, tbl, "autostash");
    in.create = try git_op_bool(ev, verb, tbl, "create");
    in.detach = try git_op_bool(ev, verb, tbl, "detach");
    in.force = try git_op_bool(ev, verb, tbl, "force");
    in.include_untracked = try git_op_bool(ev, verb, tbl, "include_untracked");
    in.prune = try git_op_bool(ev, verb, tbl, "prune");
    in.tags_flag = try git_op_bool(ev, verb, tbl, "tags");
    in.rebase_flag = try git_op_bool(ev, verb, tbl, "rebase");
    in.ff_only = try git_op_bool(ev, verb, tbl, "ff_only");
    in.set_upstream = try git_op_bool(ev, verb, tbl, "set_upstream");
    in.cached = try git_op_bool(ev, verb, tbl, "cached");
    in.recursive = try git_op_bool(ev, verb, tbl, "recursive");
    in.limit = try git_op_int(ev, verb, tbl, "limit");
    in.context = try git_op_int(ev, verb, tbl, "context");
    in.from = try git_op_int(ev, verb, tbl, "from");
    in.to = try git_op_int(ev, verb, tbl, "to");
    in.index = try git_op_int(ev, verb, tbl, "index");
    return in;
}

fn build_git_op_result(ev: *Eval, res: git_ops.OpResult) LuaFailure!TableId {
    const out = try new_table(ev);
    try put(ev, out, "ok", bool_value(res.ok));
    try put(ev, out, "exit", value.int_value(res.exit));
    try put_text(ev, out, "action", res.action);
    try put_text(ev, out, "stdout", res.stdout);
    try put_text(ev, out, "stderr", res.stderr);
    try put_text(ev, out, "text", res.text);
    if (res.sha) |s| try put_text(ev, out, "sha", s);
    if (res.branch) |b| try put_text(ev, out, "branch", b);
    if (res.upstream) |u| try put_text(ev, out, "upstream", u);
    if (res.ahead) |a| try put(ev, out, "ahead", value.int_value(a));
    if (res.behind) |b| try put(ev, out, "behind", value.int_value(b));
    if (res.clean) |cl| try put(ev, out, "clean", bool_value(cl));
    if (res.current) |cur| try put_text(ev, out, "current", cur);
    if (res.ref) |r| try put_text(ev, out, "ref", r);
    if (res.path) |p| try put_text(ev, out, "path", p);
    if (res.rev) |r| try put_text(ev, out, "rev", r);
    if (res.more) |m| try put(ev, out, "more", bool_value(m));
    if (res.files_count) |fc| try put(ev, out, "files", value.int_value(fc));
    if (res.add_lines) |al| try put(ev, out, "add", value.int_value(al));
    if (res.del_lines) |dl| try put(ev, out, "del", value.int_value(dl));
    if (res.changed.len > 0) try put(ev, out, "changed", try text_list(ev, res.changed));
    if (res.conflicts.len > 0) try put(ev, out, "conflicts", try text_list(ev, res.conflicts));

    switch (res.items) {
        .none => {},
        .status => |list| {
            const arr = try new_list(ev);
            for (list, 1..) |it, i| {
                const row = try new_table(ev);
                try put_text(ev, row, "code", it.code);
                try put_text(ev, row, "path", it.path);
                try set_at(ev, arr, @intCast(i), value.table_value(row));
            }
            try put(ev, out, "items", value.table_value(arr));
        },
        .diff => |list| {
            const arr = try new_list(ev);
            for (list, 1..) |it, i| {
                const row = try new_table(ev);
                try put_text(ev, row, "path", it.path);
                try put(ev, row, "add", value.int_value(it.add));
                try put(ev, row, "del", value.int_value(it.del));
                try put(ev, row, "binary", bool_value(it.binary));
                try set_at(ev, arr, @intCast(i), value.table_value(row));
            }
            try put(ev, out, "items", value.table_value(arr));
        },
        .commits => |list| {
            const arr = try new_list(ev);
            for (list, 1..) |it, i| {
                const row = try new_table(ev);
                try put_text(ev, row, "hash", it.hash);
                try put_text(ev, row, "subject", it.subject);
                if (it.files.len > 0) try put(ev, row, "files", try text_list(ev, it.files));
                try set_at(ev, arr, @intCast(i), value.table_value(row));
            }
            try put(ev, out, "commits", value.table_value(arr));
            try put(ev, out, "items", value.table_value(arr));
        },
        .branches => |list| {
            const arr = try new_list(ev);
            for (list, 1..) |it, i| {
                const row = try new_table(ev);
                try put_text(ev, row, "name", it.name);
                try put_text(ev, row, "sha", it.sha);
                try put(ev, row, "current", bool_value(it.current));
                try put_text(ev, row, "upstream", it.upstream);
                try put(ev, row, "remote", bool_value(it.remote));
                try set_at(ev, arr, @intCast(i), value.table_value(row));
            }
            try put(ev, out, "items", value.table_value(arr));
        },
        .tags => |list| {
            const arr = try new_list(ev);
            for (list, 1..) |it, i| {
                const row = try new_table(ev);
                try put_text(ev, row, "name", it.name);
                try put_text(ev, row, "sha", it.sha);
                try put_text(ev, row, "subject", it.subject);
                try set_at(ev, arr, @intCast(i), value.table_value(row));
            }
            try put(ev, out, "items", value.table_value(arr));
        },
        .stashes => |list| {
            const arr = try new_list(ev);
            for (list, 1..) |it, i| {
                const row = try new_table(ev);
                try put_text(ev, row, "ref", it.ref);
                try put(ev, row, "index", value.int_value(it.index));
                try put_text(ev, row, "subject", it.subject);
                try set_at(ev, arr, @intCast(i), value.table_value(row));
            }
            try put(ev, out, "items", value.table_value(arr));
        },
        .blame => |list| {
            const arr = try new_list(ev);
            for (list, 1..) |it, i| {
                const row = try new_table(ev);
                try put(ev, row, "line", value.int_value(it.line));
                try put(ev, row, "last", value.int_value(it.last));
                try put_text(ev, row, "commit", it.commit);
                try put_text(ev, row, "author", it.author);
                try put_text(ev, row, "date", it.date);
                try put_text(ev, row, "text", it.text);
                try set_at(ev, arr, @intCast(i), value.table_value(row));
            }
            try put(ev, out, "items", value.table_value(arr));
        },
    }
    return out;
}

fn git_data_show(c: Call, out: TableId, spec: []const u8, raw: []const u8) LuaFailure![]const u8 {
    const ev = c.ev;
    const rev, const path = std.mem.cutScalar(u8, spec, ':') orelse return git_incomplete(c);
    const text, const count = std.mem.cut(u8, raw, git_report.BREAK) orelse
        return git_incomplete(c);
    const total = try git_number(c, std.mem.trim(u8, count, " \r\n"));
    var lines: LineIter = .{ .s = text };
    var first: i64 = 0;
    var last: i64 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const field, _ = std.mem.cutScalar(u8, line, '\t') orelse return git_incomplete(c);
        last = (try git_number(c, std.mem.trim(u8, field, " "))).u.i;
        if (first == 0) first = last;
    }
    const show = try new_table(ev);
    try put_text(ev, show, "rev", rev);
    try put_text(ev, show, "path", path);
    try put(ev, show, "line", value.int_value(first));
    try put(ev, show, "last", value.int_value(last));
    try put(ev, show, "total", total);
    try put(ev, out, "show", value.table_value(show));
    return std.mem.trimEnd(u8, text, "\r\n");
}

/// The range of a named definition, with no comment prefix and no text matches.
fn git_tree_range(
    c: Call,
    path: []const u8,
    source: []const u8,
    symbol: []const u8,
) LuaFailure!?GitFinder.Def {
    const finder = c.context.git_finder orelse return null;
    const trees = @import("../syntax/tree_finder.zig");
    const defs = try trees.outline_defs(finder, c.ev.arena, path, source) orelse return null;
    return for (defs) |def| {
        if (std.mem.eql(u8, def.name, symbol)) break def;
    } else null;
}

// History coordinates come from the committed blob, not from an edited worktree.
fn git_symbol_history(c: Call, t: TableId, fields: TableId) LuaFailure![]const Value {
    const ev = c.ev;
    const arena = ev.arena;
    try git_alone(c, fields, &.{ "path", "symbol", "n" }, "history takes path, symbol and n");
    const path = git_text(ev, fields, "path");
    const symbol = git_text(ev, fields, "symbol");
    const name_bytes_max = 4096;
    if (path.len == 0 or path.len > name_bytes_max or path[0] == '/' or
        std.mem.findScalar(u8, path, 0) != null) return c.fail("history: give a relative path");
    if (symbol.len == 0 or symbol.len > name_bytes_max) return c.fail("history: give symbol");
    const count = try git_count(c, fields, "n", 5);
    const limit = @min(if (count == 0) 5 else count, git_report.LOG_MAX);
    const args_json = try json.encode(ev, &.{value.table_value(t)});
    if (try codemode.git_gate(ev, args_json)) |why| return c.fail(why);
    const git = switch (try codemode.git_direct(ev, git_text(ev, t, "dir"))) {
        .git => |git| git,
        .refused => |why| return c.fail(why),
    };
    const head = try git_run.run(arena, git.io, git.env, git.dir, &.{
        "show", "--format=%H", "--no-patch", "--no-show-signature", "HEAD", "--",
    }, 128);
    if (!head.success) return c.fail("history: cannot resolve HEAD");
    const revision = std.mem.trimEnd(u8, head.output, "\r\n");
    const spec = try arena.print("{s}:./{s}", .{ revision, path });
    const source = try git_run.run(arena, git.io, git.env, git.dir, &.{
        "show", "--no-ext-diff", "--no-textconv", spec, "--",
    }, git_report.BYTES_MAX);
    if (source.truncated) return c.failf("history: {s} exceeds the source limit", .{path});
    if (!source.success or std.mem.findScalar(u8, source.output, 0) != null) {
        return c.failf("history: cannot read {s} at HEAD", .{path});
    }
    const range = try git_history_range(c, path, source.output, symbol);
    const range_arg = try arena.print("{d},{d}:{s}", .{ range.from, range.to, path });
    const count_arg = try arena.print("{d}", .{limit});
    const report = try git_run.run(arena, git.io, git.env, git.dir, &.{
        "log",
        "--no-patch",
        "--no-ext-diff",
        "--no-textconv",
        "--no-decorate",
        "--no-show-signature",
        "--format=%h%x09%as%x09%an%x09%s",
        "-n",
        count_arg,
        "-L",
        range_arg,
        revision,
    }, git_report.BYTES_MAX);
    if (report.truncated) return c.fail("history: log exceeds the output limit");
    if (!report.success) return c.failf("history: git log failed (exit {d})", .{report.code});
    return git_symbol_history_answer(c, path, range, report.output, @intCast(limit));
}

fn git_history_range(
    c: Call,
    path: []const u8,
    source: []const u8,
    symbol: []const u8,
) LuaFailure!BlameRange {
    if (try git_tree_range(c, path, source, symbol)) |def| {
        return .{
            .from = def.first,
            .to = def.last,
            .want = def.last - def.first + 1,
            .symbol = symbol,
            .kind = @tagName(def.kind),
        };
    }
    const lines = try git_source_lines(c.ev.arena, source);
    if (decl_lines.find_decl(lines, symbol)) |first| {
        if (decl_lines.decl_at(lines[first - 1])) |decl| {
            if (std.mem.eql(u8, decl.name, symbol)) {
                const last = decl_lines.decl_end(lines, first);
                return .{
                    .from = @intCast(first),
                    .to = @intCast(last),
                    .want = @intCast(last - first + 1),
                    .symbol = symbol,
                    .kind = @tagName(decl.kind),
                };
            }
        }
    }
    return c.failf("history: {f} is not a definition in {s}", .{
        std.json.fmt(symbol, .{}), path,
    });
}

fn git_symbol_history_answer(
    c: Call,
    path: []const u8,
    range: BlameRange,
    raw: []const u8,
    limit: u32,
) LuaFailure![]const Value {
    const ev = c.ev;
    const arena = ev.arena;
    const out = if (c.helper == .git_data) try new_table(ev) else null;
    const items = if (out != null) try new_list(ev) else null;
    const rows = std.mem.trimEnd(u8, raw, "\r\n");
    const count = if (rows.len == 0) 0 else std.mem.count(u8, rows, "\n") + 1;
    if (count > limit) return git_incomplete(c);
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "history: {s} ({s}) {s} {d}-{d}, {d} commit{s}", .{
        range.symbol,                range.kind, path, range.from, range.to, count,
        if (count == 1) "" else "s",
    });
    var lines = std.mem.splitScalar(u8, rows, '\n');
    for (1..count + 1) |index| {
        const line = lines.next() orelse return git_incomplete(c);
        const hash, const after_hash = std.mem.cutScalar(u8, line, '\t') orelse
            return git_incomplete(c);
        const date, const after_date = std.mem.cutScalar(u8, after_hash, '\t') orelse
            return git_incomplete(c);
        const author, const subject = std.mem.cutScalar(u8, after_date, '\t') orelse
            return git_incomplete(c);
        try text.print(arena, "\n{s} {s} {s}: {s}", .{ hash, date, author, subject });
        if (items) |list| {
            const row = try new_table(ev);
            try put_text(ev, row, "hash", hash);
            try put_text(ev, row, "date", date);
            try put_text(ev, row, "author", author);
            try put_text(ev, row, "subject", subject);
            try set_at(ev, list, @intCast(index), value.table_value(row));
        }
    }
    if (out) |table| {
        const section = try git_section(c, table, "history", items.?);
        try put_text(ev, section, "path", path);
        try put_text(ev, section, "symbol", range.symbol);
        try put_text(ev, section, "kind", range.kind);
        try put(ev, section, "line", value.int_value(range.from));
        try put(ev, section, "last", value.int_value(range.to));
        try put_text(ev, table, "text", text.items);
        return lib.ret1(ev, text_result(ev, table));
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, arena, text.items));
}

fn git_source_lines(arena: Allocator, source: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const text = if (std.mem.endsWith(u8, source, "\n")) source[0 .. source.len - 1] else source;
    if (source.len > 0) {
        var split = std.mem.splitScalar(u8, text, '\n');
        while (split.next()) |line| try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));
    }
    return lines.items;
}

/// The 1-based lines of a git{blame=} call and the declaration they cover ("" when lines).
const BlameRange = struct { from: i64, to: i64, want: i64, symbol: []const u8, kind: []const u8 };

/// One run of lines from the same commit; commit "uncommitted": not in HEAD (author, date and
/// subject "").
const BlameRun = struct {
    line: i64,
    last: i64,
    commit: []const u8,
    author: []const u8 = "",
    date: []const u8 = "",
    subject: []const u8 = "",
};

/// Lines blamed in one call.
const BLAME_MAX = 400;
/// Commits whose porcelain header one blame keeps: at most one per blamed line.
const BLAME_COMMITS_MAX = BLAME_MAX;
/// Bytes of `git blame --porcelain` output one blame reads.
const BLAME_BYTES = 8 << 20;
/// Bytes of git's words about a failed blame.
const BLAME_ERROR_MAX = 4096;

/// A whole number of a blame field: an integer, a float cut to its whole part, else 0.
fn blame_number(ev: *Eval, fields: TableId, key: []const u8) i64 {
    const v = get(ev, fields, key);
    return switch (v.kind) {
        .int => v.u.i,
        .float => if (std.math.isFinite(v.u.f) and @abs(v.u.f) < 1e15) @intFromFloat(v.u.f) else 0,
        else => 0,
    };
}

/// git{blame={path, from?, to?, symbol?}}: who last changed a range of a file, one
/// `git blame --porcelain -L` run with its lines grouped into runs of one commit. A symbol gives
/// the tree's definition range when found, otherwise the line-based range.
fn git_blame(c: Call, t: TableId, fields: TableId) LuaFailure![]const Value {
    const ev = c.ev;
    const arena = ev.arena;
    const path_value = get(ev, fields, "path");
    const path = if (path_value.kind == .string) value.as_str(&ev.o, path_value) else "";
    if (path.len == 0 or path[0] == '-') return c.fail("blame: give path");
    const dir_value = get(ev, t, "dir");
    const dir = if (dir_value.kind == .string) value.as_str(&ev.o, dir_value) else "";
    const full = if (path[0] == '/' or dir.len == 0) path else try arena.print("{s}/{s}", .{
        dir, path,
    });
    const read = try c.context.read_file(ev, full);
    if (read.binary or read.err.len > 0) return c.failf("blame: cannot read {s}", .{path});
    const lines = try git_source_lines(arena, read.content);
    if (lines.len == 0) return c.failf("blame: {s} is empty", .{path});
    const range = try blame_range(c, fields, path, lines, read.content);
    var git = switch (try codemode.git_direct(ev, dir)) {
        .git => |git| git,
        .refused => |why| return c.fail(why),
    };
    git.cap = BLAME_BYTES;
    const lines_arg = try arena.print("{d},{d}", .{ range.from, range.to });
    const argv = [_][]const u8{ "blame", "--porcelain", "-L", lines_arg, "--", path };
    var started = try git.start(arena, &argv);
    const r = try git.wait(arena, &started);
    if (!r.success) {
        // The first run drops stderr, where git says why: once more with it, on failure only.
        const words = try git_run.run_with_errors(
            arena,
            git.io,
            git.env,
            git.dir,
            &argv,
            BLAME_ERROR_MAX,
        );
        const why = std.mem.trim(u8, words, " \t\r\n");
        return c.failf("blame: git blame failed (exit {d}): {s}", .{
            r.code, if (why.len > 0) why else std.mem.trim(u8, r.output, " \t\r\n"),
        });
    }
    const runs = try blame_parse(arena, r.output);
    const text = try blame_text(arena, path, range, runs);
    if (c.helper != .git_data) return lib.ret1(ev, try value.str_copy(&ev.o, arena, text));
    const out = try new_table(ev);
    const items = try new_list(ev);
    const section = try git_section(c, out, "blame", items);
    try put_text(ev, section, "path", path);
    try put(ev, section, "line", value.int_value(range.from));
    try put(ev, section, "last", value.int_value(range.to));
    try put(ev, section, "total", value.int_value(range.want));
    try put_text(ev, section, "symbol", range.symbol);
    try put_text(ev, section, "kind", range.kind);
    for (runs, 1..) |run, n| {
        const row = try new_table(ev);
        try put_text(ev, row, "path", path);
        try put(ev, row, "line", value.int_value(run.line));
        try put(ev, row, "last", value.int_value(run.last));
        try put_text(ev, row, "commit", run.commit);
        try put_text(ev, row, "author", run.author);
        try put_text(ev, row, "date", run.date);
        try put_text(ev, row, "subject", run.subject);
        try set_at(ev, items, @intCast(n), value.table_value(row));
    }
    try put_text(ev, out, "text", text);
    return lib.ret1(ev, text_result(ev, out));
}

/// The lines of a blame: from/to (to defaults to from, from to 1, both to the whole file), or
/// a symbol's declaration; at most BLAME_MAX of them.
fn blame_range(
    c: Call,
    fields: TableId,
    path: []const u8,
    lines: []const []const u8,
    source: []const u8,
) LuaFailure!BlameRange {
    const ev = c.ev;
    const n: i64 = @intCast(lines.len);
    var from = blame_number(ev, fields, "from");
    var to = blame_number(ev, fields, "to");
    const symbol_value = get(ev, fields, "symbol");
    const symbol = if (symbol_value.kind == .string) value.as_str(&ev.o, symbol_value) else "";
    var kind: []const u8 = "";
    if (symbol.len > 0) {
        if (from != 0 or to != 0) return c.fail("blame: give symbol or from/to, not both");
        if (try git_tree_range(c, path, source, symbol)) |def| {
            kind = @tagName(def.kind);
            from = def.first;
            to = def.last;
            // Keep the old blame label when its declaration is the one the tree found.
            if (def.first > 0 and def.first <= lines.len) {
                if (decl_lines.decl_at(lines[def.first - 1])) |decl| {
                    if (std.mem.eql(u8, decl.name, symbol)) kind = @tagName(decl.kind);
                }
            }
        } else {
            // Use the reference format string's intended text (lesson 96).
            const declared = decl_lines.find_decl(lines, symbol) orelse return c.failf(
                "blame: {f} is not in {s} (git{{blame={{path=..., from=, to=}}}} takes lines)",
                .{ std.json.fmt(symbol, .{}), path },
            );
            if (decl_lines.enclosing(lines, declared)) |around| {
                if (std.mem.eql(u8, around.decl.name, symbol)) kind = @tagName(around.decl.kind);
            }
            from = @intCast(declared);
            to = @intCast(@max(declared, decl_lines.decl_end(lines, declared)));
        }
    } else if (from == 0 and to == 0) {
        from = 1;
        to = n;
    } else if (to == 0) {
        to = from;
    } else if (from == 0) {
        from = 1;
    }
    if (from < 1 or from > n) {
        return c.failf("blame: line {d} is outside {s} ({d} lines)", .{ from, path, n });
    }
    if (to < from) return c.failf("blame: to {d} is before from {d}", .{ to, from });
    to = @min(to, n);
    const want = to - from + 1;
    if (want > BLAME_MAX) to = from + BLAME_MAX - 1;
    return .{ .from = from, .to = to, .want = want, .symbol = symbol, .kind = kind };
}

/// The runs of `git blame --porcelain` output: lines in order, adjacent lines of one commit
/// merged. A commit's header (author, time, zone, summary) comes with its first line only.
fn blame_parse(arena: Allocator, raw: []const u8) Allocator.Error![]const BlameRun {
    const Info = struct {
        hash: []const u8,
        author: []const u8,
        date: []const u8,
        subject: []const u8,
    };
    var infos: std.ArrayList(Info) = .empty;
    var runs: std.ArrayList(BlameRun) = .empty;
    var current: []const u8 = "";
    var line: i64 = 0;
    var author: []const u8 = "";
    var subject: []const u8 = "";
    var time: i64 = 0;
    var zone: []const u8 = "";
    var rows = std.mem.splitScalar(u8, raw, '\n');
    while (rows.next()) |row| {
        if (std.mem.startsWith(u8, row, "\t")) {
            // The line's content ends its entry.
            const known = for (infos.items) |info| {
                if (std.mem.eql(u8, info.hash, current)) break info;
            } else null;
            const info = known orelse fresh: {
                const info: Info = .{
                    .hash = current,
                    .author = author,
                    .date = try blame_date(arena, time, zone),
                    .subject = subject,
                };
                if (infos.items.len < BLAME_COMMITS_MAX) try infos.append(arena, info);
                break :fresh info;
            };
            const uncommitted = std.mem.trimStart(u8, current, "0").len == 0;
            const commit = if (uncommitted) "uncommitted" else current[0..@min(7, current.len)];
            if (runs.items.len > 0) {
                const previous = &runs.items[runs.items.len - 1];
                if (std.mem.eql(u8, previous.commit, commit) and previous.last == line - 1) {
                    previous.last = line;
                    continue;
                }
            }
            try runs.append(arena, if (uncommitted) .{
                .line = line,
                .last = line,
                .commit = commit,
            } else .{
                .line = line,
                .last = line,
                .commit = commit,
                .author = info.author,
                .date = info.date,
                .subject = info.subject,
            });
            continue;
        }
        var words = std.mem.tokenizeAny(u8, row, " \t\r");
        const first = words.next() orelse continue;
        if (first.len == 40) {
            _ = words.next() orelse continue;
            const number = words.next() orelse continue;
            current = first;
            line = std.fmt.parseInt(i64, number, 10) catch 0;
            const seen = for (infos.items) |info| {
                if (std.mem.eql(u8, info.hash, current)) break true;
            } else false;
            if (!seen) {
                author = "";
                subject = "";
                time = 0;
                zone = "";
            }
            continue;
        }
        const key, const data = std.mem.cutScalar(u8, row, ' ') orelse continue;
        const Field = enum { author, @"author-time", @"author-tz", summary };
        const field = std.meta.stringToEnum(Field, key) orelse continue;
        switch (field) {
            .author => author = data,
            .@"author-time" => time = std.fmt.parseInt(i64, data, 10) catch 0,
            .@"author-tz" => zone = data,
            .summary => subject = data,
        }
    }
    return runs.items;
}

/// YYYY-MM-DD of a unix time in the author's zone (+hhmm), as `git log --date=short` prints it.
fn blame_date(arena: Allocator, seconds: i64, zone: []const u8) Allocator.Error![]const u8 {
    var offset: i64 = 0;
    if (zone.len == 5) {
        const hours = std.fmt.parseInt(i64, zone[1..3], 10) catch 0;
        const minutes = std.fmt.parseInt(i64, zone[3..5], 10) catch 0;
        offset = (hours * 60 + minutes) * 60;
        if (zone[0] == '-') offset = -offset;
    }
    const local = std.math.clamp(seconds + offset, 0, std.math.maxInt(u32) * 64);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(local) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    return arena.print("{d:0>4}-{d:0>2}-{d:0>2}", .{
        day.year, month.month.numeric(), month.day_index + 1,
    });
}

/// A summary line, then one line per run.
fn blame_text(
    arena: Allocator,
    path: []const u8,
    range: BlameRange,
    runs: []const BlameRun,
) Allocator.Error![]const u8 {
    var commits: usize = 0;
    for (runs, 0..) |run, i| {
        const seen = for (runs[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.commit, run.commit)) break true;
        } else false;
        if (!seen) commits += 1;
    }
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "blame {s}:{d}-{d}", .{ path, range.from, range.to });
    if (range.symbol.len > 0) {
        try text.print(arena, " [{s}{s}{s}]", .{
            range.kind, if (range.kind.len > 0) " " else "", range.symbol,
        });
    }
    try text.print(arena, ": {d} commit{s}", .{ commits, if (commits == 1) "" else "s" });
    if (range.want > BLAME_MAX) {
        try text.print(arena, " [cut: {d} of {d} lines; blame from={d} shows more]", .{
            BLAME_MAX, range.want, range.to + 1,
        });
    }
    for (runs) |run| {
        try text.print(arena, "\nL{d}-{d} {s}", .{ run.line, run.last, run.commit });
        if (!std.mem.eql(u8, run.commit, "uncommitted")) {
            try text.print(arena, " {s} {s}: {s}", .{ run.date, run.author, run.subject });
        }
    }
    return text.items;
}

fn git_answer(
    c: Call,
    t: TableId,
    output: []const u8,
    names: []const []const u8,
    out: ?TableId,
) LuaFailure![]const u8 {
    const ev = c.ev;
    const symbols = git_flag(ev, t, "symbols");
    const show = get(ev, t, "show");
    if (show.kind == .string) {
        if (symbols) return git_show_symbols_answer(c, value.as_str(&ev.o, show), output, out);
        if (out) |table| return git_data_show(c, table, value.as_str(&ev.o, show), output);
        return output;
    }
    if (git_flag(ev, t, "audit")) return git_audit_answer(c, output, out);
    const rev = try text_of(ev, get(ev, t, "rev"));
    const range = try text_of(ev, get(ev, t, "range"));
    const base = try text_of(ev, get(ev, t, "base"));
    const worktree = get(ev, t, "rev").kind != .string and
        get(ev, t, "range").kind != .string;
    const patch = git_flag(ev, t, "hunks") or names.len > 0;
    const files = git_flag(ev, t, "files");
    if (out == null and names.len == 0 and !files and !symbols) {
        if (!worktree) return output;
        return git_worktree_text(c, output, base, patch, null);
    }
    const end = "\n__ymir_git_end__";
    const complete = std.mem.trimEnd(u8, output, "\r\n");
    if (complete.len > git_report.BYTES_MAX) return git_incomplete(c);
    if (!std.mem.endsWith(u8, complete, end)) return git_incomplete(c);
    const records = complete[0 .. complete.len - end.len];
    var sections = std.mem.splitSequence(u8, records, git_report.BREAK);
    const header = sections.next().?;
    var report = header;
    if (worktree) {
        const status = sections.next() orelse return git_incomplete(c);
        const commits = sections.next() orelse return git_incomplete(c);
        const diff = sections.next() orelse return git_incomplete(c);
        const check = sections.next() orelse return git_incomplete(c);
        const log = try git_log_limit(c, t, files);
        const file_log = if (files) try git_file_log(c, commits, log) else null;
        if (out) |table| {
            const from = try git_data_header(c, table, header, base);
            try git_data_rows(c, table, .{
                .status = status,
                .log = commits,
                .file_log = file_log,
                .diff = diff,
                .check = check,
            }, from, log);
        }
        var lines = std.mem.tokenizeScalar(u8, commits, '\n');
        for (0..@as(usize, @intCast(log))) |_| {
            if (lines.next() == null) break;
        }
        const log_end = if (lines.next()) |extra|
            @intFromPtr(extra.ptr) - @intFromPtr(commits.ptr)
        else
            commits.len;
        const sep = git_report.BREAK;
        var head_lines = std.mem.tokenizeScalar(u8, header, '\n');
        _ = head_lines.next();
        const head_id = head_lines.next() orelse return git_incomplete(c);
        const end_id = @intFromPtr(head_id.ptr) - @intFromPtr(header.ptr) + head_id.len;
        const shown_header = if (base.len == 0) header[0..end_id] else header;
        const work = try std.mem.concat(ev.arena, u8, &.{
            shown_header, sep,  status, sep,   if (files) "" else commits[0..log_end],
            sep,          diff, sep,    check, end,
        });
        report = try git_worktree_text(c, work, base, false, file_log);
    } else if (out != null or files) {
        if (rev.len > 0) {
            const message = sections.next() orelse return git_incomplete(c);
            if (out) |table| {
                try put_text(ev, table, "rev", rev);
                try put_text(ev, table, "message", std.mem.trim(u8, message, "\n"));
            }
        }
        const commits = sections.next() orelse return git_incomplete(c);
        const diff = sections.next() orelse return git_incomplete(c);
        const check = sections.next() orelse return git_incomplete(c);
        const log = if (rev.len > 0) 1 else try git_log_limit(c, t, files);
        const file_log = if (files) try git_file_log(c, commits, log) else null;
        if (out) |table| try git_data_rows(c, table, .{
            .status = "",
            .log = commits,
            .file_log = file_log,
            .diff = diff,
            .check = check,
        }, if (rev.len > 0) rev else range, log);
        if (file_log) |records_log| {
            var summary: std.ArrayList(u8) = .empty;
            try git_report.append_file_log(ev.arena, &summary, records_log);
            const summary_text = std.mem.trimStart(u8, summary.items, "\n");
            const diff_text = std.mem.trim(u8, header, "\n");
            report = if (summary_text.len == 0) diff_text else if (diff_text.len == 0)
                summary_text
            else
                try std.mem.concat(ev.arena, u8, &.{ summary_text, "\n", diff_text });
        }
    }
    const symbol_patch = if (symbols) sections.next() orelse return git_incomplete(c) else null;
    const hunks: []const GitHunk = if (patch) blk: {
        const body = sections.next() orelse return git_incomplete(c);
        break :blk try git_hunks(c, body, .{
            .names = names,
            .full_patch = symbol_patch orelse "",
        });
    } else &.{};
    if (sections.next() != null) return git_incomplete(c);
    if (out) |table| try git_data_hunks(c, table, hunks);
    if (patch) report = try git_hunk_text(ev.arena, report, hunks, names);
    if (symbol_patch) |body| return git_symbol_answer(c, report, body, out);
    return report;
}

fn git_symbol_answer(c: Call, summary: []const u8, patch: []const u8, out: ?TableId) LuaFailure![]const u8 {
    const ev = c.ev;
    const report = git_symbols.collect(ev.arena, c.context.git_finder, patch) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPatch => return git_incomplete(c),
        };
    if (out) |table| try git_data_symbols(ev, table, report);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(ev.arena, std.mem.trimEnd(u8, summary, "\n"));
    try git_symbols.append_text(ev.arena, &text, report);
    return std.mem.trimStart(u8, text.items, "\n");
}

fn git_data_symbols(ev: *Eval, table: TableId, report: git_symbols.Report) LuaFailure!void {
    const section = try new_table(ev);
    const files = try new_list(ev);
    for (report.files, 1..) |*file, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "path", file.path);
        try put_text(ev, row, "lang", file.lang);
        try put(ev, row, "more", value.int_value(file.more));
        const items = try new_list(ev);
        for (file.items, 1..) |*item, j| {
            const item_row = try git_symbol_row(ev, item);
            try put_text(ev, item_row, "change", @tagName(item.change));
            try set_at(ev, items, @intCast(j), value.table_value(item_row));
        }
        const hunks = try new_list(ev);
        for (file.hunks, 1..) |hunk, j| {
            try set_at(ev, hunks, @intCast(j), try value.str_copy(&ev.o, ev.arena, hunk));
        }
        try put(ev, row, "items", value.table_value(items));
        try put(ev, row, "hunks", value.table_value(hunks));
        try set_at(ev, files, @intCast(i), value.table_value(row));
    }
    try put(ev, section, "files", value.table_value(files));
    try put(ev, section, "total", value.int_value(report.total));
    try put(ev, table, "symbols", value.table_value(section));
}

fn git_symbol_row(ev: *Eval, item: *const git_symbols.Item) LuaFailure!TableId {
    const row = try new_table(ev);
    try put_text(ev, row, "name", item.def.name);
    try put_text(ev, row, "kind", @tagName(item.def.kind));
    try put(ev, row, "first", value.int_value(git_symbols.first(&item.def)));
    try put(ev, row, "last", value.int_value(item.def.last));
    try put_text(ev, row, "signature", item.signature);
    if (item.parent.len > 0) try put_text(ev, row, "parent", item.parent);
    return row;
}

fn git_show_symbols_answer(
    c: Call,
    spec: []const u8,
    raw: []const u8,
    out: ?TableId,
) LuaFailure![]const u8 {
    const ev = c.ev;
    const given_rev, const path = std.mem.cutScalar(u8, spec, ':') orelse return git_incomplete(c);
    const rev = if (given_rev.len == 0) "HEAD" else given_rev;
    const end = "\n__ymir_git_end__";
    const output = std.mem.trimEnd(u8, raw, "\r\n");
    if (output.len > git_report.BYTES_MAX) return git_incomplete(c);
    if (!std.mem.endsWith(u8, output, end)) return git_incomplete(c);
    const source = output[0 .. output.len - end.len];
    if (std.mem.findScalar(u8, source[0..@min(source.len, 8000)], 0) != null) {
        return c.failf("{s}:{s} is a binary file ({d} bytes)", .{ rev, path, source.len });
    }
    const outline = git_symbols.outline(ev.arena, c.context.git_finder, path, source) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPatch => return git_incomplete(c),
        };
    var text: std.ArrayList(u8) = .empty;
    try text.print(ev.arena, "{s}:{s}: {d} definitions ({s})", .{
        rev, path, outline.defs.len, outline.lang orelse "no grammar: line-based guesses",
    });
    const items = if (out != null) try new_list(ev) else null;
    for (0..outline.defs.len) |i| {
        const item = outline.item(i);
        const depth = outline.depth(i);
        try text.append(ev.arena, '\n');
        for (0..depth) |_| try text.appendSlice(ev.arena, "  ");
        // As the reference's code_tags.label: the definition's label first.
        const label = if (item.def.label.len > 0)
            item.def.label
        else if (item.signature.len == 0)
            item.def.name
        else
            item.signature;
        try text.print(ev.arena, "{d}-{d}  {s}", .{ item.def.first, item.def.last, label });
        if (items) |list| {
            const row = try git_symbol_row(ev, &item);
            try put(ev, row, "line", value.int_value(item.def.first));
            try put(ev, row, "depth", value.int_value(depth));
            try set_at(ev, list, @intCast(i + 1), value.table_value(row));
        }
    }
    if (out) |table| {
        const show = try git_section(c, table, "show", items.?);
        try put_text(ev, show, "rev", rev);
        try put_text(ev, show, "path", path);
    }
    return text.items;
}

fn git_file_log(c: Call, commits: []const u8, limit: i64) LuaFailure!git_report.CommitLog {
    return git_report.parse_file_log(c.ev.arena, commits, @intCast(limit)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return git_incomplete(c),
        };
}

fn git_worktree_text(
    c: Call,
    bytes: []const u8,
    base: []const u8,
    patch: bool,
    file_log: ?git_report.CommitLog,
) LuaFailure![]const u8 {
    const name = if (base.len > 0) base else null;
    return git_report.render(c.ev.arena, bytes, name, patch, file_log) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return git_incomplete(c),
        };
}

fn git_data_header(
    c: Call,
    out: TableId,
    header: []const u8,
    base: []const u8,
) LuaFailure![]const u8 {
    const ev = c.ev;
    var lines = std.mem.tokenizeScalar(u8, header, '\n');
    try put_text(ev, out, "branch", lines.next() orelse return git_incomplete(c));
    try put_text(ev, out, "head", lines.next() orelse return git_incomplete(c));
    const fork = if (base.len == 0) "HEAD" else lines.next() orelse return git_incomplete(c);
    const counts = lines.next() orelse {
        if (base.len != 0) return git_incomplete(c);
        try put(ev, out, "ahead", value.int_value(-1));
        try put(ev, out, "behind", value.int_value(-1));
        return fork;
    };
    var words = std.mem.tokenizeAny(u8, counts, " \t");
    const behind = words.next() orelse return git_incomplete(c);
    const ahead = words.next() orelse return git_incomplete(c);
    if (base.len > 0) {
        try put_text(ev, out, "base", base);
        try put_text(ev, out, "fork", fork);
    }
    try put(ev, out, "ahead", try git_number(c, ahead));
    try put(ev, out, "behind", try git_number(c, behind));
    return fork;
}

/// A value as a list: a string as a list of one; any other value as it is.
fn list_of(ev: *Eval, v: Value) LuaFailure!Value {
    if (v.kind != .string) return v;
    const list = try new_list(ev);
    try set_at(ev, list, 1, v);
    return value.table_value(list);
}

const SEARCH_NEEDS_QUERY = "search: query is required (q= and text= work too); fields: " ++
    "query, q, text, in, limit, k, n";

fn search_query(ev: *Eval, t: TableId) Value {
    return either(either(get(ev, t, "query"), get(ev, t, "q")), get(ev, t, "text"));
}

fn search_has_query(ev: *Eval, t: TableId) bool {
    const query = search_query(ev, t);
    return query.kind == .string and query.n > 0;
}

const DataReceiver = enum { search_index, lesson_store };

fn data_answer(c: Call, receiver: DataReceiver, args: TableId) LuaFailure!Value {
    const name = @tagName(receiver);
    if (!c.has_tool(name)) return c.failf("{s}: not available in this server yet", .{c.name()});
    const text = try c.call_tool(name, value.table_value(args), false);
    return json.decode(c.ev, text);
}

fn data_field(ev: *Eval, answer: Value, field: []const u8) Value {
    return if (answer.kind == .table) get(ev, answer.u.t, field) else NIL;
}

// reference: src/cm_lib/tools.odin:649
/// search{query=, in=, limit=} (or search("query")): the ranked hits of the project's search
/// index over its lessons, plan entries and subagent reports, as {items, text}. q= and text=
/// are query, k= and n= limit; in= a string is a list of one.
fn lua_search(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const named = try c.named_noted(try wrapped(ev, lib.arg(args, 0), "query", null));
    const t = named.table;
    const query = search_query(ev, t);
    if (!search_has_query(ev, t)) return c.fail(SEARCH_NEEDS_QUERY);
    const out = try new_table(ev);
    try put(ev, out, "query", query);
    try put(ev, out, "in", try list_of(ev, get(ev, t, "in")));
    try put(
        ev,
        out,
        "limit",
        either(either(get(ev, t, "limit"), get(ev, t, "k")), get(ev, t, "n")),
    );
    const answer = try data_answer(c, .search_index, out);
    if (answer.kind != .table) return lib.ret1(ev, answer);
    if (ev.o.tables.items(.meta)[@backingInt(answer.u.t)] != .object) {
        return lib.ret1(ev, answer);
    }
    if (named.note.len > 0 and data_field(ev, answer, "text").kind == .nil) {
        try put_text(ev, answer.u.t, "text", "");
    }
    return lib.ret1(ev, try with_note(ev, text_result(ev, answer.u.t), named.note));
}

// reference: src/cm_lib/tools.odin:672
/// lessons{about=, file=, symbol=, since=, topic=, limit=} finds lessons, lessons{id=, full=}
/// reads one (a string is about, a number id): the lessons as text, or with items=true their
/// items. query=, q= and text= are about, path= file; a number since= is an age in days.
fn lua_lessons(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const named = try c.named_noted(try wrapped(ev, lib.arg(args, 0), "about", "id"));
    const t = named.table;
    const out = try new_table(ev);
    const id = get(ev, t, "id");
    if (value.truthy(id)) {
        try put_text(ev, out, "action", "get");
        try put(ev, out, "id", id);
        try put(ev, out, "full", get(ev, t, "full"));
    } else {
        try put_text(ev, out, "action", "find");
        try put(
            ev,
            out,
            "about",
            either(
                either(either(get(ev, t, "about"), get(ev, t, "query")), get(ev, t, "q")),
                get(ev, t, "text"),
            ),
        );
        try put(ev, out, "file", either(get(ev, t, "file"), get(ev, t, "path")));
        try put(ev, out, "symbol", get(ev, t, "symbol"));
        const since = get(ev, t, "since");
        switch (since.kind) {
            .int, .float => try put_text(
                ev,
                out,
                "since",
                try ev.arena.print("{s}d", .{try tostring(ev, since)}),
            ),
            else => try put(ev, out, "since", since),
        }
        try put(ev, out, "topic", get(ev, t, "topic"));
        try put(ev, out, "limit", get(ev, t, "limit"));
    }
    const answer = try data_answer(c, .lesson_store, out);
    if (value.truthy(get(ev, t, "items"))) return lib.ret1(ev, data_field(ev, answer, "items"));
    return lesson_text(c, answer, named.note);
}

fn lesson_text(c: Call, answer: Value, note: []const u8) LuaFailure![]const Value {
    const ev = c.ev;
    var text = data_field(ev, answer, "text");
    if (note.len > 0 and text.kind == .nil) text = try value.str_copy(&ev.o, ev.arena, "");
    return lib.ret1(ev, try with_note(ev, text, note));
}

// reference: src/cm_lib/tools.odin:702
/// lesson{topic=, title=, symptom=, cause=, fix=, cites=, body=, id=, verified=}: saves a
/// lesson and gives its saved line. problem= is symptom, rule= fix (a list: its lines),
/// files= and paths= cites (a string: one).
fn lua_lesson(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const named = try c.named_noted(try wrapped(ev, lib.arg(args, 0), null, null));
    const t = named.table;
    const out = try new_table(ev);
    try put_text(ev, out, "action", "write");
    for ([_][]const u8{ "id", "topic", "title" }) |key| try put(ev, out, key, get(ev, t, key));
    try put(ev, out, "symptom", either(get(ev, t, "symptom"), get(ev, t, "problem")));
    try put(ev, out, "cause", get(ev, t, "cause"));
    const fix = either(get(ev, t, "fix"), get(ev, t, "rule"));
    if (is_table(ev, fix)) {
        var lines: std.ArrayList(u8) = .empty;
        const count = value.raw_len(&ev.o, fix.u.t);
        var i: i64 = 1;
        while (i <= count) : (i += 1) {
            const v = at(ev, fix.u.t, i);
            switch (v.kind) {
                .string, .int, .float => {},
                else => return c.failf(
                    "invalid value ({s}) at index {d} in table for 'concat'",
                    .{ value.type_name(v), i },
                ),
            }
            if (i > 1) try lines.append(ev.arena, '\n');
            try lines.appendSlice(ev.arena, try tostring(ev, v));
        }
        try put_text(ev, out, "fix", lines.items);
    } else {
        try put(ev, out, "fix", fix);
    }
    try put(
        ev,
        out,
        "cites",
        try list_of(
            ev,
            either(either(get(ev, t, "cites"), get(ev, t, "files")), get(ev, t, "paths")),
        ),
    );
    for ([_][]const u8{ "body", "verified" }) |key| try put(ev, out, key, get(ev, t, key));
    const answer = try data_answer(c, .lesson_store, out);
    return lesson_text(c, answer, named.note);
}

/// claim's argument table: a string or a list is paths; paths= a string is a list of one.
/// null: the argument names no paths.
pub fn claim_args(ev: *Eval, given: Value) LuaFailure!?Value {
    const t = try new_table(ev);
    try put(ev, t, "action", try value.str_copy(&ev.o, ev.arena, "claim"));
    if (given.kind == .string) {
        const list = try new_list(ev);
        try set_at(ev, list, 1, given);
        try put(ev, t, "paths", value.table_value(list));
        return value.table_value(t);
    }
    if (!is_table(ev, given)) return null;
    const paths = get(ev, given.u.t, "paths");
    if (paths.kind == .nil and at(ev, given.u.t, 1).kind != .nil) {
        try put(ev, t, "paths", given);
    } else if (paths.kind == .string) {
        const list = try new_list(ev);
        try set_at(ev, list, 1, paths);
        try put(ev, t, "paths", value.table_value(list));
        try put(ev, t, "priority", get(ev, given.u.t, "priority"));
    } else if (is_table(ev, paths)) {
        try put(ev, t, "paths", paths);
        try put(ev, t, "priority", get(ev, given.u.t, "priority"));
    } else return null;
    return value.table_value(t);
}

test "codemode helpers: every helper has a usage line and a return text" {
    for (std.enums.values(Helper)) |helper| {
        const spec = SPECS.get(helper);
        try std.testing.expect(spec.usage.len > 0);
        try std.testing.expect(spec.returns.len > 0);
    }
    try std.testing.expectEqualStrings("check{paths={...}}", SPECS.get(.check).usage);
    try std.testing.expectEqual(Helper.pick, helper_of("pick").?);
    try std.testing.expectEqual(@as(?Helper, null), helper_of("pik"));
    try std.testing.expect(is_coordination(.plan));
    try std.testing.expect(!is_coordination(.pick));
}

test "codemode helpers: consult and ask_user are tools, not script globals" {
    try std.testing.expect(!is_coordination(.consult));
    try std.testing.expect(!is_coordination(.ask_user));
}
