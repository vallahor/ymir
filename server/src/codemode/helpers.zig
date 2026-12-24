//! The codemode helpers: the global functions a script calls next to the catalog tools. Each helper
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
const prompts = @import("../prompts/codemode.zig");
const prompt_texts = @import("../prompts/texts.zig");
const surface = @import("surface.zig");
const discovery = @import("discovery.zig");
const file_helpers = @import("file_helpers.zig");
const context_capture = @import("context_capture.zig");
const workflow_context = @import("../subagent/workflow_context.zig");
const check_items = @import("check_items.zig");
const tool_fields = @import("tool_fields.zig");
const checks_config = @import("checks_config.zig");
const SpecTests = @import("SpecTests.zig");
const test_report = @import("test_report.zig");
const test_context = @import("test_context.zig");
const lua_parsers = @import("lua_parsers.zig");
const regex_call = @import("../regex/call.zig");
const Matcher = @import("../regex/regex.zig").Matcher;
const steps_lane = @import("steps_lane.zig");
const build_gate = @import("../harness/build_gate.zig");
const platform_paths = @import("../platform/paths.zig");
const red_green_mod = @import("../subagent/red_green.zig");
const git_ops = @import("../git/ops.zig");
const subagent_query = @import("../subagent/query.zig");
const fs_ops = @import("fs_ops.zig");
const fs_utils = @import("fs_utils.zig");
const os_tag = @import("builtin").os.tag;
const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const LuaFailure = value.Error;
const NIL = value.NIL;

pub const Helper = @import("tool_names.zig").Helper;
/// The global coordination helpers: each calls `Coordination.call` and is bound in globals.
pub const COORDINATION = [_]Helper{
    .wait,
    .msg,
    .files,
    .symbols,
    .db,
    .changes,
    .me,
    .parent,
    .siblings,
    .transcript,
    .claim,
    .decision,
    .done,
    .backlog,
    .branch,
    .request,
    .workflow,
    .commitment,
    .plan,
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
    /// Accepted alias keys for this helper, kept in sync across `is_alias`, `static_check`,
    /// and `check_named` while staying out of the canonical `fields` list.
    aliases: []const []const u8 = &.{},
};

const SUBAGENT_FILTER_FIELDS = [_][]const u8{
    "ids",        "id",         "state", "match",   "plan",      "step", "merged", "has_worktree",
    "has_branch", "older_than", "tree",  "orphans", "leftovers",
};

const SUBAGENT_LIST_FIELDS = SUBAGENT_FILTER_FIELDS ++ [_][]const u8{ "offset", "limit" };
const SUBAGENT_CLEANUP_FIELDS = SUBAGENT_FILTER_FIELDS ++ [_][]const u8{
    "filters", "dry", "expect", "discard",
};

const FILES_FIELDS = [_][]const u8{
    "path", "glob", "depth",
};
const SYMBOLS_FIELDS = [_][]const u8{
    "kind", "path", "glob", "name", "match", "body", "context", "lang", "into",
};
const DB_FIELDS = [_][]const u8{
    "target", "from", "sql", "args", "of", "schema",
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
    "history",
    "args",
};

/// claim's usage, also its error for an argument that names no paths.
pub const CLAIM_USAGE = "claim{paths={\"src/a.zig\"}}";

pub const PICK_USAGE = "pick(r, {\"path\",\"line\"}, max?): r is a structured result, a list of " ++
    "item tables or one record";

const DECISION_FIELDS = [_][]const u8{ "what", "why", "evidence", "result", "step", "plan" };
const SUBAGENT_WAIT_USAGE = "workflow.wait{ids={\"w1\"}, seconds=30}: fields ids, mail, seconds";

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
    .check = .{
        .fields = &.{"paths"},
        .aliases = &.{"path"},
        .usage = "check{paths={...}}",
        .returns = "{ok, report, items, text}",
    },
    .tests = .{
        .fields = &.{ "packages", "names", "seconds" },
        .aliases = &.{ "filter", "only", "run", "filters", "timeout" },
        .usage = "tests{packages?, names?, seconds?}",
        .returns = "{ok, passed, failed, failures, leaks, log, text, ...}",
    },
    .gate = .{
        .fields = &.{ "seconds", "wait", "job" },
        .aliases = &.{"timeout"},
        .usage = "gate{seconds?, wait?, job?}",
        .returns = "{ok, job, state, failed?, not_run, steps, text}",
    },
    .steps = .{
        .fields = null,
        .usage = "steps{{\"build\", \"make\"}, {\"test\", \"make test\", seconds=600}, \"make " ++
            "lint\", seconds=N}",
        .returns = "{ok, failed?, not_run, steps={{name, command, ok, exit, tail}}, text}",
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
        .aliases = &.{ "cmd", "timeout", "pattern" },
        .usage = "wait_for{path=\"run.log\", match=\"EXIT\"}",
        .returns = "{found, line?, reason, seconds, tail, text}",
    },
    .procs = .{
        .fields = &.{ "match", "regex" },
        .aliases = &.{"pattern"},
        .usage = "procs{match=\"X\"}",
        .returns = "{items={{pid, ppid, etime, rss_kb, command}}, text}",
    },
    .disk = .{
        .fields = &.{ "dir", "floor" },
        .aliases = &.{"path"},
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
        .aliases = &.{"timeout"},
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
        .aliases = &.{ "cwd", "limit", "ref", "n" },
        .usage = "git" ++
            "{base?, rev?, range?, paths?, names?, log?, show=\"REV:PATH\", " ++
            "blame={path,from?,to?}}",
        .returns = "the git output as text (or structured table with {structured=true})",
    },
    .search = .{
        .fields = &.{ "query", "q", "text", "in", "scope", "limit", "k", "n" },
        .usage = "search{query, [\"in\"]?|scope?, limit?}",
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
        .aliases = &.{"n"},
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
        .fields = &.{ "ids", "mail", "seconds", "call", "timeout", "for", "arg", "job" },
        .aliases = &.{ "id", "run" },
        .usage = "wait{mail=true, seconds?, call?}",
        .returns = "mail text, or nil and the text after the time",
    },
    .subagent = .{
        .fields = null,
        .usage = "subagent.<verb>{task, ...}",
        .returns = "{run, role, text}",
    },
    .agent = .{
        .fields = null,
        .usage = "agent.<verb>{...}",
        .returns = "result of orchestrator, oracle, summarize, or status",
    },
    .subagent_list = .{
        .fields = &SUBAGENT_LIST_FIELDS,
        .usage = "workflow.list{ids?, state?, match?, plan?, step?, merged?, has_worktree?, " ++
            "has_branch?, older_than?, tree?, orphans?, leftovers?, offset?, limit?}",
        .returns = "rows, text",
    },
    .subagent_status = .{
        .fields = &.{ "id", "activity", "brief", "minutes" },
        .aliases = &.{"run"},
        .usage = "workflow.status{id?, activity?, brief?, minutes?}",
        .returns = "status, activity or brief data and text",
    },
    .subagent_cancel = .{
        .fields = &.{ "id", "force", "reason" },
        .aliases = &.{"run"},
        .usage = "workflow.cancel{id, force?, reason?}",
        .returns = "{text}",
    },
    .subagent_wait = .{
        .fields = &.{ "ids", "mail", "seconds" },
        .aliases = &.{ "id", "run", "timeout" },
        .usage = SUBAGENT_WAIT_USAGE,
        .returns = "the subagent status for each id, and an optional notice field",
    },
    .subagent_handoff = .{
        .fields = &.{ "id", "model", "effort", "limit", "give", "restart", "text", "name" },
        .aliases = &.{"run"},
        .usage = "workflow.handoff{id, model?, effort?, limit?, give?, restart?, text?}",
        .returns = "{run, text} or {text}",
    },
    .subagent_cleanup = .{
        .fields = &SUBAGENT_CLEANUP_FIELDS,
        .aliases = &.{"run"},
        .usage = "workflow.cleanup{ids?|filters?, dry?, expect?, discard?}",
        .returns = "{runs, text} or text",
    },
    .msg = .{
        .fields = &.{ "to", "text", "call", "reply", "urgent" },
        .usage = "msg{to?, text, call?, reply?, urgent?}",
        .returns = "{resumed?, text}",
    },
    .files = .{
        .fields = &FILES_FIELDS,
        .usage = "files{path?, glob?, depth?}",
        .returns = "Collection ({rows, count, total, totals, more, qid, text})",
    },
    .symbols = .{
        .fields = &SYMBOLS_FIELDS,
        .usage = "symbols{kind?=\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", path?, glob?, name?, match?, body?, context?, lang?}",
        .returns = "Collection ({rows, count, total, totals, more, qid, text})",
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
        .fields = &DB_FIELDS,
        .usage = "db{target?=\"session\"|\"project\"|\"planner\"|\"ymir\"|path, from?, sql?, args?, of?, schema?}",
        .returns = "Collection ({rows, count, more, qid?, columns?, text})",
    },
    .transcript = .{
        .fields = &.{ "id", "role", "tool", "grep", "from", "last", "limit", "project" },
        .aliases = &.{ "tail", "match", "pattern", "run" },
        .usage = "transcript{id}",
        .returns = "{items, more, source?, text}",
    },
    .claim = .{
        .fields = &.{ "paths", "priority" },
        .aliases = &.{"path"},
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
    .ask_user = .{
        .fields = &.{"questions"},
        .usage = "ask_user{questions={{question, options or kind}}}",
        .returns = "the user's answers as text",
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
        .fields = &.{
            "action",          "code",   "path", "name",   "args",
            "ref",             "run",    "id",   "inline", "idempotency_key",
            "source_revision", "match",  "tag",  "tier",   "model",
            "effort",          "models",
        },
        .usage = "workflow.start{name=|path=|code=, args?}, " ++
            "workflow.run{name=|path=|code=, args?, inline?}, " ++
            "workflow.catalog{match?, tag?, tier?}, " ++
            "workflow.wait/status/cancel/handoff/list/cleanup/resume/patch",
        .returns = "{run, text} or {workflows, count, text}",
    },
    .commitment = .{
        .fields = &.{
            "add",    "kind",   "source", "parts", "run",    "id",    "part", "state",
            "branch", "commit", "gate",   "test",  "reason", "check", "file",
        },
        .usage = "commitment{add=TEXT, kind=KIND, source={...}, parts?, run?} or " ++
            "commitment{id=N, part?, state=STATE, ...} or commitment{check=true} or " ++
            "commitment{file=PATH | {{text=, kind=, source=}, ...}}",
        .returns = "{id?, kind?, source?, state?, parts?, text, ids?, existing_ids?, " ++
            "added?, skipped?, file?, ok?, unowned_open?, merged_unverified?, " ++
            "merged_unverified_parts?, open_requests?}",
    },
    .plan = .{
        .fields = &.{
            "action", "title",   "summary", "steps", "plan",   "id",       "step",   "state",
            "brief",  "who",     "needs",   "uses",  "accept", "notes",    "skills", "checks",
            "kind",   "verdict", "text",    "what",  "why",    "evidence", "result", "decision",
        },
        .usage = "plan{title=TITLE, steps={...}, summary?} or " ++
            "plan{step=N, state?=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\", " ++
            "brief?, checks?} or plan{}",
        .returns = "{plan?, text}",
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
    /// The caller is a subagent run: its wait call is the catalog wait tool, which ends the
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
    /// Current git tree state fingerprint for the caller's checkout; empty when unavailable.
    tree_state: ?*const fn (*anyopaque, Allocator) Allocator.Error![]const u8 = null,
    /// Clears the script-scoped `symbols{into=...}` cache; called around scripts and on edits.
    clear_into_cache: ?*const fn (*anyopaque) void = null,
};

// ---- the native helpers

/// The items pick keeps when no max is given.
const PICK_MAX: i64 = 200;
/// The longest wait of wait_for, in seconds.
const WAIT_S_MAX: i64 = 3600;
/// The most processes procs gives: the most rows of one query.
const PROCS_MAX: usize = 500;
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
        const fields: []const []const u8 = ACCEPTED.get(helper);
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

/// The keys of git{} that `git_aliases` reads: an alias, or a field that an alias replaces.
const GitAlias = enum { cwd, show, limit, log, ref, n };

/// Comptime map of every helper's declared `Spec.aliases`, keeping `is_alias`, `static_check`,
/// and `check_named` automatically in sync.
const ALIAS_SETS = blk: {
    @setEvalBranchQuota(20_000);
    var sets = std.EnumArray(Helper, std.StaticStringMap(void)).initUndefined();
    for (std.enums.values(Helper)) |helper| {
        const aliases = SPECS.get(helper).aliases;
        var pairs: [aliases.len]struct { []const u8 } = undefined;
        for (aliases, 0..) |alias, i| pairs[i] = .{alias};
        sets.set(helper, .initComptime(pairs));
    }
    const final = sets;
    break :blk final;
};

/// A key the helper takes as an alias for one of its fields when that field is not given.
pub fn is_alias(helper: Helper, key: []const u8) bool {
    return ALIAS_SETS.get(helper).has(key);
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
/// names the tool and the call, as for a plain NAME{...} call that failed.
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
    /// Records source snippet windows rendered in `check{}` failures into session read-state.
    note_snippet_reads: ?*const fn (*Eval, []const u8) Allocator.Error!void = null,
};

/// The native function of each helper; null: the helper is bound elsewhere (the file helpers,
/// outcome and fmt by the codemode run and the string library, the coordination helpers by the
/// Coordination interface).
const NATIVES = std.EnumArray(Helper, ?value.Builtin).init(.{
    .pick = lua_pick,
    .lines = lua_lines,
    .fmt = null,
    .signature = lua_signature,
    .contract = lua_contract,
    .check = lua_check,
    .tests = lua_tests,
    .gate = lua_gate,
    .steps = lua_steps,
    .wait_for = lua_wait_for,
    .procs = lua_procs,
    .disk = lua_disk,
    .remove = lua_remove,
    .headless = lua_headless,
    .stacks = lua_stacks,
    .git = lua_git,
    .search = lua_search,
    .lessons = lua_lessons,
    .lesson = lua_lesson,
    .outcome = null,
    .wait = null,
    .subagent = null,
    .agent = null,
    .subagent_list = null,
    .subagent_status = null,
    .subagent_cancel = null,
    .subagent_wait = null,
    .subagent_handoff = null,
    .subagent_cleanup = null,
    .msg = null,
    .files = null,
    .symbols = null,
    .changes = null,
    .me = null,
    .parent = null,
    .siblings = null,
    .db = null,
    .transcript = null,
    .claim = null,
    .decision = null,
    .done = null,
    .ask_user = null,
    .backlog = null,
    .branch = null,
    .request = null,
    .workflow = null,
    .commitment = null,
    .plan = null,
});
/// Binds the native helpers as bare globals over `helper_tools` (the internal catalog table).
/// Call it after the other helpers are bound.
pub fn setup(
    ev: *Eval,
    helper_tools: TableId,
    catalog_tools: []const catalog_module.Tool,
    read_file: ReadFile,
    read_page: ReadPage,
    tool_error: ToolError,
    helper_bash: HelperBash,
    amend: ?Amend,
    outcome_note: ?OutcomeNote,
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
    // Bind the callable `git` table: `git{...}` via `__call`; `git.<name>` raises with the form.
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
        try value.raw_set_str(&ev.o, ev.arena, mt, "__index", try lib.builtin(
            ev,
            "git.__index",
            lua_git_index,
        ));
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, "git", value.table_value(git_tbl));
    }
    // Bind the workflow namespace table: `workflow.start`, `.run`, `.resume`, `.patch`, `.catalog`.
    // Management methods (`wait`, `status`, `cancel`, `handoff`, `list`, `cleanup`) are attached
    // onto the same table in `codemode.setup_workflow_management`.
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
        const wf_cat = try lib.builtin(ev, "workflow.catalog", lua_workflow_catalog);
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(wf_cat.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, wf_tbl, "catalog", wf_cat);
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, "workflow", value.table_value(wf_tbl));
    }
    // Native file facts and cross-platform filesystem helpers: globals with helpers context.
    const facts = [_]struct { []const u8, value.Builtin }{
        .{ "stat", lua_stat },
        .{ "disk_free", lua_disk_free },
        .{ "mv", lua_mv },
        .{ "cp", lua_cp },
        .{ "mkdir", lua_mkdir },
        .{ "rm", lua_rm },
        .{ "chmod", lua_chmod },
        .{ "ln", lua_ln },
        .{ "touch", lua_touch },
        .{ "du", lua_du },
        .{ "sha256", lua_sha256 },
        .{ "which", lua_which },
        .{ "diff", lua_diff },
        .{ "tar", lua_tar },
        .{ "unzip", lua_unzip },
    };
    for (facts) |entry| {
        const f = try lib.builtin(ev, entry[0], entry[1]);
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(f.u.func))] = context;
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, entry[0], f);
    }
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
) ?TableId {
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
        return context.tools;
    }
    return null;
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
/// Gives the helpers' context the callback that records rendered failure snippets into read-state.
pub fn bind_snippet_reads(
    ev: *Eval,
    cb: ?*const fn (*Eval, []const u8) Allocator.Error!void,
) void {
    const states = ev.o.natives.items(.state);
    const builtins = ev.o.natives.items(.builtin);
    for (states, builtins) |state, builtin| {
        const pointer = state orelse continue;
        if (!is_helper_native(builtin)) continue;
        const context: *Context = @ptrCast(@alignCast(pointer));
        context.note_snippet_reads = cb;
        return;
    }
}

fn is_helper_native(builtin: value.Builtin) bool {
    if (builtin == lua_workflow_run or builtin == lua_workflow_start or
        builtin == lua_workflow_resume or builtin == lua_workflow_patch or
        builtin == lua_workflow_catalog or
        builtin == lua_git_call or builtin == lua_git_index) return true;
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
fn lua_workflow_catalog(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_workflow_action(ev, args, f, .catalog);
}

const TakenContext = struct { rest: Value, captured: context_capture.Captured };

/// Takes `context` out of the arguments of workflow.start; `rest` is a copy without it.
fn take_context(ev: *Eval, args: []const Value, root: []const u8) LuaFailure!?TakenContext {
    if (args.len == 0 or args[0].kind != .table) return null;
    const given = value.raw_get_str(&ev.o, args[0].u.t, "context");
    if (given.kind == .nil) return null;
    const captured = try context_capture.capture(ev, given, root);
    const rest = try value.new_table(&ev.o, ev.arena, 0, .none);
    var it: json.Entries = .{};
    while (it.next(&ev.o, args[0].u.t)) |entry| {
        if (entry.k.kind == .string and
            std.mem.eql(u8, value.as_str(&ev.o, entry.k), "context")) continue;
        try value.raw_set(&ev.o, ev.arena, rest, entry.k, entry.v);
    }
    return .{ .rest = value.table_value(rest), .captured = captured };
}

fn lua_workflow_action(
    ev: *Eval,
    call_args: []const Value,
    f: FuncId,
    action: WorkflowAction,
) LuaFailure![]const Value {
    const context: *Context = @ptrCast(@alignCast(
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(f))].?,
    ));
    // Before the checks below: a failed value of `context` is a line, and does not stop the start.
    const captured = if (action == .start) try take_context(ev, call_args, context.root) else null;
    const args: []const Value = if (captured) |taken| &.{taken.rest} else call_args;
    if (action != .catalog) try codemode.refuse_mutating_after_read_error(ev);
    try eval.check_tainted_args(ev, args);
    const link = context.coordination orelse return eval.throw(
        ev,
        "workflow: not available in this server yet",
    );
    const fn_name = switch (action) {
        .run => "workflow.run",
        .start => "workflow.start",
        .@"resume" => "workflow.resume",
        .patch => "workflow.patch",
        .catalog => "workflow.catalog",
    };
    const tbl = if (action == .catalog and (args.len == 0 or args[0].kind == .nil))
        try value.new_table(&ev.o, ev.arena, 0, .none)
    else
        try lib.check_table(ev, args, 0, fn_name);
    const allowed: []const []const u8 = switch (action) {
        .run => &.{
            "code",            "path",   "name",
            "args",            "model",  "effort",
            "models",          "inline", "idempotency_key",
            "source_revision",
        },
        .start => &.{
            "code",            "path",    "name",
            "args",            "model",   "effort",
            "models",          "inline",  "idempotency_key",
            "source_revision", "context",
        },
        .@"resume" => &.{ "ref", "run", "id" },
        .patch => &.{ "run", "ref", "id", "code" },
        .catalog => &.{ "match", "tag", "tier" },
    };
    var problems: std.ArrayList([]const u8) = .empty;
    try tool_fields.unknown_fields(ev, tbl, allowed, &problems);
    if (problems.items.len > 0) {
        return eval.throw(
            ev,
            try tool_fields.refusal_named(ev.arena, fn_name, problems.items, allowed),
        );
    }
    const req_tbl = try value.new_table(&ev.o, ev.arena, 0, .none);
    const act_val = try value.str_copy(&ev.o, ev.arena, @tagName(action));
    try value.raw_set_str(&ev.o, ev.arena, req_tbl, "action", act_val);
    var it: json.Entries = .{};
    while (it.next(&ev.o, tbl)) |entry| {
        try value.raw_set(&ev.o, ev.arena, req_tbl, entry.k, entry.v);
    }
    var args_json: []const u8 = try ev.arena.dupe(
        u8,
        try json.encode(ev, &.{value.table_value(req_tbl)}),
    );
    // C18: a computed argument meets the gate here; a literal one met it before the script ran.
    if (try codemode.gate_check(ev, "workflow", args_json)) |why| return eval.throw(ev, why);
    if (captured) |taken| {
        // The items only read, and each read meets the gate of the agent that runs it.
        const data = try workflow_context.encode(ev.arena, taken.captured.items);
        const data_val = try value.str_copy(&ev.o, ev.arena, data);
        try value.raw_set_str(&ev.o, ev.arena, req_tbl, "context", data_val);
        args_json = try ev.arena.dupe(
            u8,
            try json.encode(ev, &.{value.table_value(req_tbl)}),
        );
    }
    const r = try link.call(link.context, ev.arena, .workflow, args_json, context.stop, null);
    if (r.failed) return eval.throw(ev, r.text);
    if (r.details_json.len == 0) {
        return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, r.text));
    }
    const decoded = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, r.details_json));
    if (decoded.kind != .table) return lib.ret1(ev, decoded);
    if (captured) |taken| {
        const text = value.raw_get_str(&ev.o, decoded.u.t, "text");
        const head = if (text.kind == .string) value.as_str(&ev.o, text) else r.text;
        const inline_stages = value.truthy(value.raw_get_str(&ev.o, tbl, "inline"));
        const joined = try std.mem.concat(ev.arena, u8, &.{
            head,
            "\n",
            taken.captured.receipt,
            if (inline_stages) "\n  not sent to inline stages: this session has the values" else "",
        });
        const joined_val = try value.str_copy(&ev.o, ev.arena, joined);
        try value.raw_set_str(&ev.o, ev.arena, decoded.u.t, "text", joined_val);
    }
    return lib.ret1(ev, text_result(ev, decoded.u.t));
}

/// A path argument as an error shows it: the text, or "nil" or the type of a value that is
/// no string.
pub fn path_shown(ev: *const Eval, v: Value) []const u8 {
    return switch (v.kind) {
        .string => value.as_str(&ev.o, v),
        else => value.type_name(v),
    };
}

/// read's error for a path that is the last line of a run{} result.
pub fn exit_line_text(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return arena.print(
        "read({s}): this is the last line of a run result (its exit and time), not a " ++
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
        const files_top_ok = helper == .files and is_files_top_filter(k);
        const known = if (form.custom_fields) named: {
            if (std.mem.eql(u8, k, "expect")) break :named true;
            for (fields) |field| {
                if (std.mem.eql(u8, k, field)) break :named true;
            }
            break :named false;
        } else is_field(helper, k) or (helper != .git and is_alias(helper, k)) or files_top_ok;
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
        } else if (helper == .done) {
            try problems.append(ev.arena, try ev.arena.print(
                "unknown field {s} ({s})",
                .{ k, done_unknown_field_where(k) },
            ));
        } else if ((helper == .files or helper == .symbols or helper == .db) and collection_op_hint(k) != null) {
            try problems.append(ev.arena, try ev.arena.print(
                "unknown field {s} ({s})",
                .{ k, collection_op_hint(k).? },
            ));
        } else if ((helper == .files or helper == .symbols or helper == .db) and is_query_column_hint(k)) {
            try problems.append(ev.arena, try ev.arena.print(
                "unknown field {s} (chain :where{{{s}=...}} on the returned Collection)",
                .{ k, k },
            ));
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
        .msg => &.{.{ .field = "text" }},
        .done => &.{.{ .field = "status" }},
        // schema=true, from/table, continue/recall/queries, or sql satisfies db{}.
        .db => if (value.truthy(get(ev, t, "schema")) or
            get(ev, t, "sql").kind != .nil or
            get(ev, t, "from").kind != .nil or
            get(ev, t, "continue").kind != .nil or
            get(ev, t, "recall").kind != .nil or
            get(ev, t, "queries").kind != .nil)
            &.{}
        else
            &.{.{
                .field = "from",
                .choice = "table/entity/qid, sql=SELECT, schema=true, or continue=/recall=",
            }},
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
        else => null,
    };
    const msg = if (form) |whole|
        try std.mem.concat(ev.arena, u8, &.{ problem, "\nform: ", whole })
    else
        problem;
    return if (at_caller(helper, from_lua)) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
}

const DONE_UNKNOWN_WHERE = std.StaticStringMap([]const u8).initComptime(.{
    .{
        "result",
        "pass task-kind fields directly on done{} " ++
            "(cause, red_green, answer, doc_path, verdict) or put details in summary",
    },
    .{ "root_cause", "put in cause (for fix) or summary" },
    .{ "reason", "put in summary" },
    .{ "message", "put in summary" },
    .{ "details", "put in summary" },
    .{ "error", "put in summary or issues" },
    .{ "note", "put in summary or notes" },
    .{ "report", "put in summary" },
    .{ "output", "put in summary" },
    .{ "tests", "put in red_green or checks" },
    .{ "test", "put in red_green or checks" },
    .{ "proof", "put in red_green or checks" },
    .{ "evidence", "put in red_green or checks" },
    .{ "files", "put notes in summary (host fills git files)" },
    .{ "commit", "put notes in summary (host fills git sha)" },
    .{ "sha", "put notes in summary (host fills git sha)" },
    .{ "branch", "put notes in summary (host fills git branch)" },
});
/// Top-level filter keys accepted directly on `query{from="files", ...}` and merged into `where`.
pub const FilesTopFilter = enum { kind, depth };

pub fn is_files_top_filter(key: []const u8) bool {
    return std.meta.stringToEnum(FilesTopFilter, key) != null;
}

/// Known query table columns that models commonly misplace at top-level instead of inside `where`.
const QUERY_TABLE_COLUMNS = std.StaticStringMap(void).initComptime(.{
    .{ "name", {} },      .{ "dir", {} },      .{ "kind", {} },      .{ "depth", {} },
    .{ "line", {} },      .{ "end_line", {} }, .{ "enclosing", {} }, .{ "enclosing_type", {} },
    .{ "signature", {} }, .{ "text", {} },     .{ "bytes", {} },     .{ "lines", {} },
    .{ "ext", {} },       .{ "mtime", {} },    .{ "frecency", {} },  .{ "ignored", {} },
    .{ "tree_size", {} }, .{ "target", {} },   .{ "key", {} },       .{ "key_path", {} },
    .{ "node_kind", {} }, .{ "level", {} },    .{ "heading", {} },   .{ "parent", {} },
    .{ "pid", {} },       .{ "ppid", {} },     .{ "pgid", {} },      .{ "state", {} },
    .{ "etime", {} },     .{ "rss_kb", {} },   .{ "cmd", {} },       .{ "job", {} },
    .{ "owned", {} },     .{ "source", {} },   .{ "col", {} },       .{ "severity", {} },
    .{ "code", {} },      .{ "message", {} },  .{ "sender", {} },    .{ "recipient", {} },
    .{ "author", {} },    .{ "status", {} },   .{ "role", {} },      .{ "title", {} },
    .{ "plan", {} },      .{ "step", {} },     .{ "run", {} },       .{ "hash", {} },
    .{ "subject", {} },   .{ "date", {} },     .{ "branch", {} },    .{ "caller", {} },
    .{ "type", {} },
});

const COLLECTION_OP_HINTS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "where", "chain :where{...} on the returned Collection" },
    .{ "select", "chain :select{...} on the returned Collection" },
    .{ "order", "chain :sort_by(\"col\"|\"-col\") on the returned Collection" },
    .{ "limit", "chain :take(n) on the returned Collection" },
    .{ "max", "chain :take(n) on the returned Collection" },
    .{ "offset", "chain :drop(n) on the returned Collection" },
    .{ "group", "chain :agg(group, spec, order?) or :top(col, n?) on the returned Collection" },
    .{ "agg", "chain :agg(group?, spec, order?) on the returned Collection" },
    .{ "count", "chain :count() on the returned Collection" },
    .{ "having", "chain :agg(...):where{...} on the returned Collection" },
    .{ "continue", "chain :next() or :all() on the returned Collection" },
    .{ "cursor", "chain :next() or :all() on the returned Collection" },
    .{ "recall", "chain :next() or :all() on the returned Collection" },
    .{ "paths", "pass path={\"a\",\"b\"} (list) instead" },
    .{ "patterns", "pass pattern={\"a\",\"b\"} (list) instead" },
    .{ "names", "pass name={\"a\",\"b\"} (list) instead" },
});

pub fn collection_op_hint(key: []const u8) ?[]const u8 {
    return COLLECTION_OP_HINTS.get(key);
}

pub fn is_query_column_hint(key: []const u8) bool {
    return QUERY_TABLE_COLUMNS.has(key);
}

fn done_unknown_field_where(key: []const u8) []const u8 {
    return DONE_UNKNOWN_WHERE.get(key) orelse
        "put content in summary or a task-kind field: cause, answer, doc_path, verdict";
}

const DONE_FORM = "done{status=\"pass\"|\"issues\"|\"blocked\", summary=\"...\", " ++
    "checks={{cmd=\"./test.sh\", exit=0}} or {{n=1, pass=true}}, issues={\"...\"}, " ++
    "not_checked={\"...\"}}";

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
    const plural_ids = get(ev, given.u.t, "ids");
    if (value.truthy(plural_ids) and !is_table(ev, plural_ids)) {
        return eval.throw(ev, SUBAGENT_WAIT_USAGE);
    }
    var single_id = get(ev, given.u.t, "id");
    if (!value.truthy(single_id)) single_id = get(ev, given.u.t, "run");
    const named_ids = if (value.truthy(plural_ids)) plural_ids else single_id;
    const ids = either(named_ids, given);
    const fields = try new_table(ev);
    const list = try new_list(ev);
    if (is_table(ev, ids)) {
        const length: usize = @intCast(value.raw_len(&ev.o, ids.u.t));
        for (1..length + 1) |index| {
            const i: i64 = @intCast(index);
            try set_at(ev, list, i, at(ev, ids.u.t, i));
        }
    } else if (value.truthy(single_id)) {
        try set_at(ev, list, 1, single_id);
    } else {
        return eval.throw(ev, SUBAGENT_WAIT_USAGE);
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

/// The structured status/activity/brief table has no top-level null fields, and its text is
/// never nil: a brief (or an activity list) displays its text field; a single activity row
/// has a line field, which is its text too; with neither, the text is empty.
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
    if (get(ev, out, "text").kind != .string) {
        const line = get(ev, out, "line");
        if (line.kind == .string) {
            try put(ev, out, "text", line);
        } else {
            try put_text(ev, out, "text", "");
        }
    }
    return text_result(ev, out);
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
    return (try coordination_fields_noted(ev, helper, given)).value;
}

/// `coordination_fields` and the note of the typos it took ("(took paln as plan)"; "" when
/// it took none), which the call's result text carries as a tool call's does.
pub const CoordinationFields = struct { value: Value, note: []const u8 = "" };

pub fn coordination_fields_noted(
    ev: *Eval,
    helper: Helper,
    given: Value,
) LuaFailure!CoordinationFields {
    assert(is_coordination(helper));
    switch (helper) {
        .decision => return .{ .value = try reference_coordination_fields(ev, helper, given) },
        else => {},
    }
    if (helper == .files) switch (given.kind) {
        .nil => {
            const out = try new_table(ev);
            try put_text(ev, out, "from", "files");
            return .{ .value = value.table_value(out) };
        },
        .string => {
            const out = try new_table(ev);
            try put_text(ev, out, "from", "files");
            try put(ev, out, "path", given);
            return .{ .value = value.table_value(out) };
        },
        else => {},
    };
    if (helper == .symbols) switch (given.kind) {
        .nil => {
            const out = try new_table(ev);
            try put_text(ev, out, "from", "symbols");
            return .{ .value = value.table_value(out) };
        },
        .string => {
            const out = try new_table(ev);
            try put_text(ev, out, "from", "symbols");
            const w = try new_table(ev);
            try put(ev, w, "name", given);
            try put(ev, out, "where", value.table_value(w));
            return .{ .value = value.table_value(out) };
        },
        else => {},
    };
    if (helper == .db) switch (given.kind) {
        .nil => return eval.throw(ev, DB_NEEDS_SQL),
        .string => {
            const out = try new_table(ev);
            try put(ev, out, "sql", given);
            return .{ .value = value.table_value(out) };
        },
        .bool => return eval.throw(ev, if (value.truthy(given))
            "attempt to index a boolean value (local 'a')"
        else
            DB_NEEDS_SQL),
        .int, .float => return eval.throw(ev, "attempt to index a number value (local 'a')"),
        else => {},
    };
    if (!is_table(ev, given)) return .{ .value = given };
    if (helper == .claim and at(ev, given.u.t, 1).kind != .nil) return .{ .value = given };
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
    if (helper == .subagent_status or helper == .subagent_cancel or helper == .subagent_handoff) {
        const run_alias = get(ev, copy, "run");
        if (run_alias.kind != .nil) {
            if (get(ev, copy, "id").kind == .nil) try put(ev, copy, "id", run_alias);
            try put(ev, copy, "run", NIL);
        }
    }
    if (helper == .subagent_cleanup) {
        const run_alias = get(ev, copy, "run");
        if (run_alias.kind != .nil) {
            if (get(ev, copy, "ids").kind == .nil) {
                if (run_alias.kind == .table) {
                    try put(ev, copy, "ids", run_alias);
                } else {
                    const list = try value.new_table(&ev.o, ev.arena, 1, .none);
                    try value.raw_set(&ev.o, ev.arena, list, value.int_value(1), run_alias);
                    try put(ev, copy, "ids", value.table_value(list));
                }
            }
            try put(ev, copy, "run", NIL);
        }
    }
    const input = value.table_value(copy);
    if (helper == .subagent_cancel) {
        const named = try check_named_form(ev, helper, input, false, .{
            .fields = &.{ "id", "force", "reason" },
            .field_text = "id, force, reason",
            .required = &.{.{ .field = "id" }},
            .custom_fields = true,
        });
        return .{ .value = value.table_value(named.table), .note = named.note };
    }
    if (helper == .wait and
        (value.truthy(get(ev, copy, "ids")) or
            value.truthy(get(ev, copy, "id")) or
            value.truthy(get(ev, copy, "run"))))
    {
        if (!value.truthy(get(ev, copy, "mail")))
            return .{ .value = try subagent_wait_fields(ev, input, NIL) };
    }
    const named = try check_named_noted(ev, helper, input, ev.builtin_lua);
    if (helper == .transcript) try transcript_args(ev, named.table);
    if (helper == .files) try normalize_files_args(ev, named.table);
    if (helper == .symbols) try normalize_symbols_args(ev, named.table);
    return .{ .value = value.table_value(named.table), .note = named.note };
}

const SymbolsKind = enum { defs, refs, callers, imports, calls };

fn normalize_files_args(ev: *Eval, t: TableId) LuaFailure!void {
    const dir_alias = get(ev, t, "dir");
    if (dir_alias.kind != .nil) {
        if (get(ev, t, "path").kind == .nil) try put(ev, t, "path", dir_alias);
        try put(ev, t, "dir", NIL);
    }
    if (get(ev, t, "continue").kind == .nil and get(ev, t, "recall").kind == .nil) {
        try put_text(ev, t, "from", "files");
    }
}

fn calls_name_col_val(ev: *Eval, v: Value) []const u8 {
    if (v.kind == .string) {
        if (std.mem.findAny(u8, value.as_str(&ev.o, v), ".:") != null) return "callee";
    }
    return "leaf";
}

fn calls_name_col_list(ev: *Eval, list: TableId) []const u8 {
    const n = value.raw_len(&ev.o, list);
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        const item = value.raw_get(&ev.o, list, value.int_value(i));
        if (item.kind == .string and std.mem.findAny(u8, value.as_str(&ev.o, item), ".:") != null) {
            return "callee";
        }
    }
    return "leaf";
}
fn normalize_symbols_args(ev: *Eval, t: TableId) LuaFailure!void {
    // A definition kind, such as `fn` or `struct`, can only mean the definitions of that kind.
    const def_kind_val = get(ev, t, "kind");
    if (def_kind_val.kind == .string) {
        const raw = value.as_str(&ev.o, def_kind_val);
        if (def_kind.is_kind_name(raw)) {
            try put_text(ev, t, "kind", "defs");
            try merge_where_field(ev, t, "kind", def_kind_val);
        }
    }
    const kind_val = get(ev, t, "kind");
    const kind: SymbolsKind = if (kind_val.kind == .nil) .defs else blk: {
        if (kind_val.kind != .string) {
            return eval.throw_at_caller(
                ev,
                "symbols: kind must be one of defs, refs, callers, imports, or calls",
            );
        }
        const raw = value.as_str(&ev.o, kind_val);
        break :blk std.meta.stringToEnum(SymbolsKind, raw) orelse return eval.throw_at_caller(
            ev,
            try ev.arena.print(
                "symbols: unknown kind '{s}' (expected defs, refs, callers, imports, or calls)",
                .{raw},
            ),
        );
    };
    try put(ev, t, "kind", NIL);
    const into_val = get(ev, t, "into");
    if (into_val.kind != .nil) {
        if (into_val.kind != .string or value.as_str(&ev.o, into_val).len == 0) {
            return eval.throw_at_caller(
                ev,
                "symbols{}: into must be one folder or file (a string)",
            );
        }
        switch (kind) {
            .calls, .callers, .imports, .refs => {},
            else => return eval.throw_at_caller(ev, try ev.arena.print(
                "symbols{{}}: into= does not go with kind=\"{t}\"; use " ++
                    "symbols{{kind=\"calls\", into=\"{s}\"}}, or kind=\"callers\", " ++
                    "\"imports\", or \"refs\"",
                .{ kind, value.as_str(&ev.o, into_val) },
            )),
        }
    }
    const body_val = get(ev, t, "body");
    if (body_val.kind != .nil) {
        if (body_val.kind != .bool) {
            return eval.throw_at_caller(ev, "symbols{}: body must be a boolean");
        }
        if (body_val.u.b) {
            if (kind != .defs) {
                return eval.throw_at_caller(
                    ev,
                    "symbols{}: body=true is only supported with kind=\"defs\"",
                );
            }
            const sel_val = get(ev, t, "select");
            if (sel_val.kind != .nil and !select_includes_body_keys(ev, sel_val)) {
                return eval.throw_at_caller(
                    ev,
                    "symbols{}: body=true requires \"path\" and \"line\" in select " ++
                        "(or omit select)",
                );
            }
        }
    }
    const qid_val = get(ev, t, "qid");
    if (qid_val.kind != .nil) {
        if (qid_val.kind != .string or value.as_str(&ev.o, qid_val).len == 0) {
            return eval.throw_at_caller(ev, "symbols{}: qid must be a non-empty string");
        }
        if (get(ev, t, "path").kind != .nil or get(ev, t, "paths").kind != .nil) {
            return eval.throw_at_caller(ev, "symbols{}: pass qid or path/paths, not both");
        }
    }
    if (get(ev, t, "continue").kind == .nil and get(ev, t, "recall").kind == .nil) {
        const entity: []const u8 = switch (kind) {
            .defs => "symbols",
            .refs => "refs",
            .callers => "callers",
            .imports => "imports",
            .calls => "calls",
        };
        try put_text(ev, t, "from", entity);
    }
    const name_val = get(ev, t, "name");
    const names_val = get(ev, t, "names");
    const match_val = get(ev, t, "match");
    if (name_val.kind != .nil and names_val.kind != .nil) {
        return eval.throw_at_caller(ev, "symbols{}: pass name or names, not both");
    }
    if (match_val.kind != .nil and (name_val.kind != .nil or names_val.kind != .nil)) {
        return eval.throw_at_caller(ev, "symbols{}: pass match or name/names, not both");
    }
    if (name_val.kind != .nil) {
        try put(ev, t, "name", NIL);
        if (name_val.kind == .table) {
            const clean_names = try validate_symbols_names(ev, name_val);
            switch (kind) {
                .callers => {
                    if (get(ev, t, "callee").kind != .nil or get(ev, t, "callees").kind != .nil) {
                        return eval.throw_at_caller(
                            ev,
                            "symbols{}: pass name/names or callee/callees, not both",
                        );
                    }
                    try put(ev, t, "callees", value.table_value(clean_names));
                },
                .imports => try merge_where_one_of(ev, t, "target", clean_names),
                .calls => try merge_where_one_of(
                    ev,
                    t,
                    calls_name_col_list(ev, clean_names),
                    clean_names,
                ),
                .defs, .refs => try merge_where_one_of(ev, t, "name", clean_names),
            }
        } else {
            switch (kind) {
                .callers => {
                    if (get(ev, t, "callee").kind == .nil) try put(ev, t, "callee", name_val);
                },
                .imports => try merge_where_field(ev, t, "target", name_val),
                .calls => try merge_where_field(
                    ev,
                    t,
                    calls_name_col_val(ev, name_val),
                    name_val,
                ),
                .defs, .refs => try merge_where_field(ev, t, "name", name_val),
            }
        }
    } else if (names_val.kind != .nil) {
        try put(ev, t, "names", NIL);
        if (names_val.kind == .string) {
            switch (kind) {
                .callers => {
                    if (get(ev, t, "callee").kind == .nil) try put(ev, t, "callee", names_val);
                },
                .imports => try merge_where_field(ev, t, "target", names_val),
                .calls => try merge_where_field(
                    ev,
                    t,
                    calls_name_col_val(ev, names_val),
                    names_val,
                ),
                .defs, .refs => try merge_where_field(ev, t, "name", names_val),
            }
        } else {
            const clean_names = try validate_symbols_names(ev, names_val);
            switch (kind) {
                .callers => {
                    if (get(ev, t, "callee").kind != .nil or get(ev, t, "callees").kind != .nil) {
                        return eval.throw_at_caller(
                            ev,
                            "symbols{}: pass names or callee/callees, not both",
                        );
                    }
                    try put(ev, t, "callees", value.table_value(clean_names));
                },
                .imports => try merge_where_one_of(ev, t, "target", clean_names),
                .calls => try merge_where_one_of(
                    ev,
                    t,
                    calls_name_col_list(ev, clean_names),
                    clean_names,
                ),
                .defs, .refs => try merge_where_one_of(ev, t, "name", clean_names),
            }
        }
    } else if (match_val.kind != .nil) {
        try put(ev, t, "match", NIL);
        const col: []const u8 = switch (kind) {
            .imports => "target",
            .callers, .calls => "callee",
            .defs, .refs => "name",
        };
        const is_regex = match_val.kind == .string and
            is_name_regex(value.as_str(&ev.o, match_val));
        const ic_val: Value = if (is_regex) blk: {
            const raw = value.as_str(&ev.o, match_val);
            // The scan matches nothing with a pattern that does not compile.
            _ = Matcher.compile(ev.arena, raw, .{
                .hash_comments = false,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return eval.throw_at_caller(ev, try ev.arena.print(
                    "symbols{{}}: match=\"{s}\" is not a valid regular expression. " ++
                        "Next step: give only the name, or put \\ before the symbol",
                    .{raw},
                )),
            };
            break :blk match_val;
        } else if (match_val.kind == .string) blk: {
            const raw = value.as_str(&ev.o, match_val);
            if (raw.len == 0) {
                return eval.throw_at_caller(ev, "symbols{}: match must be a non-empty string or list");
            }
            if (std.mem.findScalar(u8, raw, '|') == null) {
                break :blk match_val;
            }
            const parts_tbl = try value.new_table(&ev.o, ev.arena, 4, .array);
            var out_idx: i64 = 1;
            var it = std.mem.splitScalar(u8, raw, '|');
            while (it.next()) |part| {
                const trimmed = std.mem.trim(u8, part, " \t");
                if (trimmed.len == 0) continue;
                try value.raw_set(
                    &ev.o,
                    ev.arena,
                    parts_tbl,
                    value.int_value(out_idx),
                    try value.str_copy(&ev.o, ev.arena, trimmed),
                );
                out_idx += 1;
            }
            if (out_idx == 1) {
                return eval.throw_at_caller(ev, "symbols{}: match must be a non-empty string or list");
            }
            break :blk value.table_value(parts_tbl);
        } else if (match_val.kind == .table) blk: {
            const clean = try validate_symbols_names(ev, match_val);
            break :blk value.table_value(clean);
        } else {
            return eval.throw_at_caller(ev, "symbols{}: match must be a non-empty string or list");
        };
        const op = try new_table(ev);
        try put(ev, op, if (is_regex) "match" else "icontains", ic_val);
        try merge_where_field(ev, t, col, value.table_value(op));
    }
    if (kind == .callers and
        get(ev, t, "callee").kind == .nil and get(ev, t, "callees").kind == .nil and
        get(ev, t, "qid").kind == .nil and get(ev, t, "where").kind == .nil and
        get(ev, t, "continue").kind == .nil and get(ev, t, "recall").kind == .nil and
        get(ev, t, "schema").kind == .nil)
    {
        return eval.throw_at_caller(
            ev,
            "symbols{kind=\"callers\"} requires name=, names=, or match=; " ++
                "use kind=\"calls\" to list or aggregate all calls",
        );
    }
    if (kind == .defs) try normalize_defs_where_kind(ev, t);
    if ((kind == .callers or kind == .imports) and
        get(ev, t, "qid").kind == .nil and get(ev, t, "paths").kind == .nil)
    {
        const glob_val = get(ev, t, "glob");
        if (glob_val.kind != .nil and glob_val.kind != .string) {
            return eval.throw_at_caller(ev, "symbols{}: glob must be a string");
        }
    }
}
const def_kind = @import("../scout/def_kind.zig");
const DefKindAlias = def_kind.DefKindAlias;

/// Expands shorthand `where={kind=...}` aliases (`"fn"|"func"` -> `{"function", "method"}`,
/// `"const"` -> `{"constant", "variable"}`, `"var"` -> `{"variable"}`) on `symbols{kind="defs"}`,
/// both as scalar strings and inside `in`/`one_of`/`any_of`.
pub fn normalize_defs_where_kind(ev: *Eval, t: TableId) LuaFailure!void {
    const where_v = get(ev, t, "where");
    if (where_v.kind != .table) return;
    const kv = get(ev, where_v.u.t, "kind");
    if (kv.kind == .string) {
        const s = value.as_str(&ev.o, kv);
        if (std.meta.stringToEnum(DefKindAlias, s)) |alias| {
            const targets = alias.expanded();
            if (targets.len == 1) {
                try put(ev, where_v.u.t, "kind", try value.str_copy(&ev.o, ev.arena, targets[0]));
            } else {
                const arr = try new_list(ev);
                for (targets, 1..) |target, idx| {
                    try value.raw_set(
                        &ev.o,
                        ev.arena,
                        arr,
                        value.int_value(@intCast(idx)),
                        try value.str_copy(&ev.o, ev.arena, target),
                    );
                }
                const op = try new_table(ev);
                try put(ev, op, "one_of", value.table_value(arr));
                try put(ev, where_v.u.t, "kind", value.table_value(op));
            }
        }
        return;
    }
    if (kv.kind != .table) return;
    const list_ops = [_][]const u8{ "in", "one_of", "any_of" };
    for (list_ops) |op_name| {
        const lv = get(ev, kv.u.t, op_name);
        if (lv.kind != .table) continue;
        const n = value.raw_len(&ev.o, lv.u.t);
        var has_alias = false;
        var i: i64 = 1;
        while (i <= n) : (i += 1) {
            const item = at(ev, lv.u.t, i);
            if (item.kind == .string and
                std.meta.stringToEnum(DefKindAlias, value.as_str(&ev.o, item)) != null)
            {
                has_alias = true;
                break;
            }
        }
        if (!has_alias) continue;
        const expanded = try new_list(ev);
        var out_idx: i64 = 1;
        i = 1;
        while (i <= n) : (i += 1) {
            const item = at(ev, lv.u.t, i);
            if (item.kind == .string) {
                if (std.meta.stringToEnum(DefKindAlias, value.as_str(&ev.o, item))) |alias| {
                    for (alias.expanded()) |target| {
                        try value.raw_set(
                            &ev.o,
                            ev.arena,
                            expanded,
                            value.int_value(out_idx),
                            try value.str_copy(&ev.o, ev.arena, target),
                        );
                        out_idx += 1;
                    }
                    continue;
                }
            }
            try value.raw_set(&ev.o, ev.arena, expanded, value.int_value(out_idx), item);
            out_idx += 1;
        }
        try put(ev, kv.u.t, op_name, value.table_value(expanded));
    }
}

/// The names without the empty ones: `enclosing` is "" for a hit outside every definition, and a
/// list plucked from hits holds it.
fn validate_symbols_names(ev: *Eval, names_val: Value) LuaFailure!TableId {
    const err_msg = "symbols{}: names must be a non-empty list of non-empty strings";
    if (names_val.kind != .table) return eval.throw_at_caller(ev, err_msg);
    const n = value.raw_len(&ev.o, names_val.u.t);
    if (n <= 0) return eval.throw_at_caller(ev, err_msg);
    const out = try value.new_table(&ev.o, ev.arena, 0, .array);
    var kept: i64 = 0;
    var idx: i64 = 1;
    while (idx <= n) : (idx += 1) {
        const item = value.raw_get(&ev.o, names_val.u.t, value.int_value(idx));
        if (item.kind != .string) return eval.throw_at_caller(ev, err_msg);
        if (value.as_str(&ev.o, item).len == 0) continue;
        kept += 1;
        try value.raw_set(&ev.o, ev.arena, out, value.int_value(kept), item);
    }
    if (kept == 0) return eval.throw_at_caller(ev, err_msg);
    return out;
}
fn select_includes_body_keys(ev: *Eval, sel_val: Value) bool {
    if (sel_val.kind != .table) return false;
    const n = value.raw_len(&ev.o, sel_val.u.t);
    var has_path = false;
    var has_line = false;
    var idx: i64 = 1;
    while (idx <= n) : (idx += 1) {
        const item = value.raw_get(&ev.o, sel_val.u.t, value.int_value(idx));
        if (item.kind != .string) continue;
        const s = value.as_str(&ev.o, item);
        if (std.mem.eql(u8, s, "path")) has_path = true;
        if (std.mem.eql(u8, s, "line")) has_line = true;
    }
    return has_path and has_line;
}

fn merge_where_one_of(
    ev: *Eval,
    t: TableId,
    col: []const u8,
    list_tbl: TableId,
) LuaFailure!void {
    const op = try new_table(ev);
    try put(ev, op, "one_of", value.table_value(list_tbl));
    try merge_where_field(ev, t, col, value.table_value(op));
}

/// True for a symbols{match=} text that only a regular expression can mean. `.`, a `$` before a
/// name and a `?` after one occur in names, so alone they keep the literal search.
fn is_name_regex(text: []const u8) bool {
    if (std.mem.findAny(u8, text, "^*+\\([{") != null) return true;
    var branches = std.mem.splitScalar(u8, text, '|');
    while (branches.next()) |branch| {
        if (branch.len > 1 and branch[branch.len - 1] == '$') return true;
    }
    return false;
}

fn merge_where_field(ev: *Eval, t: TableId, col: []const u8, val: Value) LuaFailure!void {
    const existing = get(ev, t, "where");
    if (existing.kind == .table) {
        if (get(ev, existing.u.t, col).kind == .nil) try put(ev, existing.u.t, col, val);
        return;
    }
    if (existing.kind == .nil) {
        const w = try new_table(ev);
        try put(ev, w, col, val);
        try put(ev, t, "where", value.table_value(w));
    }
}

/// True when a `db{...}` call uses declarative query features or `target=` and routes through
/// `query_sql` (instead of legacy raw-SQL `db_read.db`).
pub fn db_uses_query_backend(ev: *Eval, fields: Value) bool {
    if (fields.kind != .table) return false;
    const t = fields.u.t;
    for ([_][]const u8{
        "target",   "from",   "where",  "select",  "order",  "group",  "agg",
        "having",   "format", "by",     "value",   "slice",  "full",   "with",
        "continue", "cursor", "recall", "queries", "count",  "offset", "partial",
        "rev",      "range",  "base",   "staged",  "window", "tail",   "to",
        "pipe",     "on",     "keep",
    }) |key| {
        if (get(ev, t, key).kind != .nil) return true;
    }
    return false;
}

/// Rewrites `db{}` target/name aliases into `db=` before dispatching to `query_with`.
pub fn normalize_db_for_query(ev: *Eval, fields: Value) LuaFailure!void {
    if (fields.kind != .table) return;
    const t = fields.u.t;
    const target = get(ev, t, "target");
    if (target.kind != .nil) {
        if (get(ev, t, "db").kind == .nil) try put(ev, t, "db", target);
        try put(ev, t, "target", NIL);
    }
    const name = get(ev, t, "name");
    if (name.kind != .nil) {
        if (get(ev, t, "db").kind == .nil) try put(ev, t, "db", name);
        try put(ev, t, "name", NIL);
    }
}

/// transcript's row count is `last or limit`: a number or a numeric string, else the arithmetic
/// error that `limit + 1` gives. A false field is no value.
fn transcript_args(ev: *Eval, t: TableId) LuaFailure!void {
    const aliases = [_]struct { field: []const u8, names: []const []const u8 }{
        .{ .field = "id", .names = &.{"run"} },
        .{ .field = "last", .names = &.{"tail"} },
        .{ .field = "grep", .names = &.{ "match", "pattern" } },
    };
    for (aliases) |alias| {
        for (alias.names) |name| {
            const given = get(ev, t, name);
            if (given.kind == .nil) continue;
            if (get(ev, t, alias.field).kind == .nil) try put(ev, t, alias.field, given);
            try put(ev, t, name, NIL);
        }
    }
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

const DB_NEEDS_SQL = "db: from, sql, or schema=true is required; " ++
    "fields: target, from, sql, args, of, schema (chain :where/:select/:sort_by/:take on the returned Collection)";

/// db{"SELECT ..."} gives sql; query= and q= are sql, table= is from, params= is args,
/// db=/path= map to name (or target when declarative query fields are present).
fn db_aliases(ev: *Eval, t: TableId) LuaFailure!void {
    if (at(ev, t, 1).kind != .nil and get(ev, t, "sql").kind == .nil) {
        try put(ev, t, "sql", at(ev, t, 1));
        try set_at(ev, t, 1, NIL);
    }
    const aliases = [_]struct { field: []const u8, names: []const []const u8 }{
        .{ .field = "sql", .names = &.{ "query", "q" } },
        .{ .field = "from", .names = &.{"table"} },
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
    const dest = if (db_uses_query_backend(ev, value.table_value(t))) "target" else "name";
    const db_alias = get(ev, t, "db");
    if (db_alias.kind != .nil) {
        if (get(ev, t, dest).kind == .nil) try put(ev, t, dest, db_alias);
        try put(ev, t, "db", NIL);
    }
    if (get(ev, t, "from").kind == .nil) {
        const path_alias = get(ev, t, "path");
        if (path_alias.kind != .nil) {
            if (get(ev, t, dest).kind == .nil) try put(ev, t, dest, path_alias);
            try put(ev, t, "path", NIL);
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
    /// Caller passed `{structured=true}` as the second argument (e.g. `git({...}, {structured=true})`).
    structured: bool = false,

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
    /// server has none. NAME of a helper is the helper itself, so only the catalog counts.
    fn tool_for(c: Call) LuaFailure!void {
        if (!c.has_tool(c.name())) return c.failf(
            "{s}: not available in this server yet (no {s} tool)",
            .{ c.name(), c.name() },
        );
    }

    /// NAME(args) or, structured, NAME(args, {structured=true, expect="any"}): the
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
            .lines => c.failf("{s}: a path string is required", .{c.name()}),
            else => c.failf(
                "{s}({s}): a path string is required",
                .{ c.name(), path_shown(ev, path_value) },
            ),
        };
        const path = try ev.arena.dupe(u8, value.as_str(&ev.o, path_value));
        if (std.mem.startsWith(u8, path, "[exit ")) {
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

/// `text_result` for a result with a contract: each key of `surface.result_keys(shape)` holds
/// a value. A key without one is a fault of the route that made the table. The call fails and
/// names the key: a script does not get a table whose contract key reads as nil.
pub fn checked_result(ev: *Eval, t: TableId, shape: surface.Shape) LuaFailure!Value {
    for (surface.result_keys(shape)) |key| {
        if (value.raw_get_str(&ev.o, t, @tagName(key)).kind != .nil) continue;
        return eval.throw(ev, try ev.arena.print(
            "internal: a {t} result has no `{t}` key",
            .{ shape, key },
        ));
    }
    return text_result(ev, t);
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

/// Converts an unambiguous Lua scalar (string, integer, finite float, boolean) to a string.
/// Rejects nil, NaN/Inf, tables, functions, threads, and pending handles by returning null.
pub fn lua_scalar_to_str(ev: *Eval, v: Value) Allocator.Error!?[]const u8 {
    return switch (v.kind) {
        .string => value.as_str(&ev.o, v),
        .bool => if (v.u.b) "true" else "false",
        .int => blk: {
            var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
            break :blk try ev.arena.dupe(u8, value.int_text(&buf, v.u.i));
        },
        .float => blk: {
            if (!std.math.isFinite(v.u.f)) break :blk null;
            var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
            break :blk try ev.arena.dupe(u8, value.fmt_float(&buf, v.u.f));
        },
        else => null,
    };
}

/// Extracts an exact i64 from a Lua integer or an exact integral finite float (e.g. 4/2 == 2.0).
pub fn lua_exact_int(v: Value) ?i64 {
    return switch (v.kind) {
        .int => v.u.i,
        .float => blk: {
            const f = v.u.f;
            if (!std.math.isFinite(f) or @trunc(f) != f) break :blk null;
            break :blk value.float_int(f);
        },
        else => null,
    };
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

/// pick(r, fields, max): the named fields of each item or row of a result, a list or one record.
/// The fields are a list (`{"a", "b"}`) or string arguments (`"a", "b"`); `max` comes after them.
fn lua_pick(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const keep_usage = PICK_USAGE ++ "; give the fields to keep";
    const r = lib.arg(args, 0);
    if (r.kind != .table and r.kind != .nil) return eval.throw(ev, PICK_USAGE);
    var fields: std.ArrayList([]const u8) = .empty;
    const given = lib.arg(args, 1);
    var max_at: usize = 2;
    if (given.kind == .string) {
        // Each string argument is a field: the loop ends at the last argument.
        max_at = 1;
        while (lib.arg(args, max_at).kind == .string) : (max_at += 1) {
            try fields.append(ev.arena, try text_of(ev, lib.arg(args, max_at)));
        }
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
    const max_value = lib.arg(args, max_at);
    if (max_value.kind != .nil) {
        if (max_value.kind != .int or max_value.u.i < 1) return eval.throw(
            ev,
            "pick: max is an integer from 1",
        );
        max = max_value.u.i;
    }
    if (r.kind == .nil) {
        const items = try new_list(ev);
        const out = try new_table(ev);
        try put(ev, out, "items", value.table_value(items));
        try put(ev, out, "shown", value.int_value(0));
        try put_text(ev, out, "text", "");
        try put(ev, out, "truncated", bool_value(false));
        try put(ev, out, "total", value.int_value(0));
        return lib.ret1(ev, text_result(ev, out));
    }
    // A structured result holds its items in `items`; a grep{} or query{} result in `rows`.
    var items_value = get(ev, r.u.t, "items");
    if (items_value.kind != .table) items_value = get(ev, r.u.t, "rows");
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
            const v = try pick_field(ev, item.u.t, field);
            try put(ev, kept, field, v);
            if (parts > 0) try lines.append(ev.arena, ' ');
            parts += 1;
            try lines.print(ev.arena, "{s}={s}", .{ field, try shown(ev, v) });
        }
        try set_at(ev, items, i, value.table_value(kept));
    }
    if (shown_count > 0) try pick_known(
        ev,
        if (result) r.u.t else null,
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
        const more_cut = switch (more.kind) {
            .bool => more.u.b,
            .int => more.u.i > 0,
            .float => more.u.f > 0,
            else => false,
        };
        source_cut =
            (truncated.kind == .bool and truncated.u.b) or
            (partial.kind == .bool and partial.u.b) or more_cut;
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

/// Derives `receiver` or `leaf` from a qualified `callee` (`a.b.c` -> `a.b` + `c`, `ns::fn` -> `ns` + `fn`).
fn derived_callee_field(callee: []const u8, field: []const u8) ?[]const u8 {
    const is_leaf = std.mem.eql(u8, field, "leaf");
    const is_receiver = !is_leaf and std.mem.eql(u8, field, "receiver");
    if (!is_leaf and !is_receiver) return null;
    const dot = std.mem.findScalarLast(u8, callee, '.');
    const colons = std.mem.findLast(u8, callee, "::");
    if (dot != null and (colons == null or dot.? > colons.? + 1)) {
        return if (is_leaf) callee[dot.? + 1 ..] else callee[0..dot.?];
    }
    if (colons) |pos| {
        return if (is_leaf) callee[pos + 2 ..] else callee[0..pos];
    }
    return if (is_leaf) callee else "";
}

/// `item[field]`. Derives `receiver`/`leaf` from `callee` on `calls` rows when omitted from default
/// columns. A field with a dot ("a.b") that the item does not have is a path: each part is read
/// from the table before it, and a part that is not there gives nil.
fn pick_field(ev: *Eval, item: TableId, field: []const u8) LuaFailure!Value {
    const direct = get(ev, item, field);
    if (direct.kind != .nil) return direct;
    if (std.mem.findScalar(u8, field, '.') == null) {
        const callee = get(ev, item, "callee");
        if (callee.kind == .string) {
            if (derived_callee_field(value.as_str(&ev.o, callee), field)) |part| {
                return value.str_copy(&ev.o, ev.arena, part);
            }
        }
        return NIL;
    }
    var node = value.table_value(item);
    var parts = std.mem.splitScalar(u8, field, '.');
    while (parts.next()) |part| {
        if (!is_table(ev, node)) return NIL;
        node = get(ev, node.u.t, part);
    }
    return node;
}

/// True when one of the first `count` items has a value at the end of the dotted path `field`.
fn pick_path_found(ev: *Eval, all: TableId, single: bool, count: i64, field: []const u8) LuaFailure!bool {
    if (std.mem.findScalar(u8, field, '.') == null) return false;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const item = if (single) value.table_value(all) else at(ev, all, i);
        if ((try pick_field(ev, item.u.t, field)).kind != .nil) return true;
    }
    return false;
}
/// The fields pick keeps for every result kind, also when no item has them.
const PICK_KNOWN = [_][]const u8{
    "after",
    "before",
    "bytes",
    "col",
    "def",
    "depth",
    "kind",
    "label",
    "last",
    "line",
    "lines",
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
/// the items have. For `query{from=...}` results (`columns` + `entity`), selected SQL columns are
/// accepted even when all values are nil, and valid schema columns omitted from the default
/// projection name `select={...}`.
fn pick_known(
    ev: *Eval,
    outer: ?TableId,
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
    var entity_name: ?[]const u8 = null;
    if (outer) |tbl| {
        const cols = get(ev, tbl, "columns");
        if (is_table(ev, cols)) {
            const col_n = value.raw_len(&ev.o, cols.u.t);
            var ci: i64 = 1;
            while (ci <= col_n) : (ci += 1) {
                const col = at(ev, cols.u.t, ci);
                if (col.kind == .string) try keys.append(ev.arena, value.as_str(&ev.o, col));
            }
        }
        const ent = get(ev, tbl, "entity");
        if (ent.kind == .string) entity_name = value.as_str(&ev.o, ent);
    }
    var missing: std.ArrayList([]const u8) = .empty;
    var unselected: std.ArrayList([]const u8) = .empty;
    const has_callee = contains(keys.items, "callee");
    for (fields) |field| {
        if (contains(keys.items, field)) continue;
        if (has_callee and (std.mem.eql(u8, field, "receiver") or std.mem.eql(u8, field, "leaf"))) continue;
        if (entity_name == null and contains(&PICK_KNOWN, field)) continue;
        if (try pick_path_found(ev, all, single, count, field)) continue;
        if (entity_name) |ent| {
            if (subagent_query.entity_has_field(ent, field)) {
                if (!contains(unselected.items, field)) try unselected.append(ev.arena, field);
                continue;
            }
        }
        if (!contains(missing.items, field)) try missing.append(ev.arena, field);
    }
    if (missing.items.len == 0 and unselected.items.len == 0) return;
    // The keys the rows have come first; the kept fields of an AST or grep row (a row with
    // path, line or symbol) come after them, only for such rows.
    var names: std.ArrayList([]const u8) = .empty;
    for (keys.items) |k| {
        if (!contains(names.items, k)) try names.append(ev.arena, k);
    }
    std.mem.sort([]const u8, names.items, {}, text_less);
    const ast_like = entity_name == null and (contains(keys.items, "path") or
        contains(keys.items, "line") or contains(keys.items, "symbol"));
    if (ast_like) for (PICK_KNOWN) |k| {
        if (!contains(names.items, k)) try names.append(ev.arena, k);
    };
    const fields_list = try std.mem.join(ev.arena, ", ", names.items);
    if (unselected.items.len > 0) {
        const ent = entity_name.?;
        const unsel_list = try std.mem.join(ev.arena, ", ", unselected.items);
        if (missing.items.len == 0) {
            return eval.throw(
                ev,
                try ev.arena.print(
                    "pick: field {s} not in db{{from=\"{s}\"}} columns; fields: {s}; " ++
                        "pass select={{...}} to db{{from=\"{s}\"}}",
                    .{ unsel_list, ent, fields_list, ent },
                ),
            );
        }
        return eval.throw(
            ev,
            try ev.arena.print(
                "pick: unknown field {s}; unselected schema field {s} " ++
                    "(pass select={{...}} to db{{from=\"{s}\"}}); fields: {s}",
                .{
                    try std.mem.join(ev.arena, ", ", missing.items),
                    unsel_list,
                    ent,
                    fields_list,
                },
            ),
        );
    }
    return eval.throw(
        ev,
        try ev.arena.print(
            "pick: unknown field {s}; fields: {s}",
            .{
                try std.mem.join(ev.arena, ", ", missing.items),
                fields_list,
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

fn contains_text(list: []const []const u8, text: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

/// The catalog entry for a bare discovery name, including tools that are not nested
/// and human-readable `mcp.<server>.<tool>` names.
fn discovery_tool(tools: []const catalog_module.Tool, name: []const u8) ?catalog_module.Tool {
    for (tools) |tool| {
        if (!tool.listed and helper_of(tool.name) == .agent) continue;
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
        "unknown tool: {s}; help(\"<topic>\") searches the tools and signature(NAME) " ++
            "gives a form.{s} This is a runtime discovery miss; do not replay earlier effects.",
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
    if (kind == .array) {
        var wrote: usize = 0;
        for (kind.array.items) |item| {
            if (item != .string) continue;
            if (wrote > 0) try report.append(arena, '|');
            try report.appendSlice(arena, item.string);
            wrote += 1;
        }
        if (wrote == 0) try report.appendSlice(arena, "unknown");
        return;
    }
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
    .{"msg"}, .{"subagent"}, .{"wait"}, .{"edit"}, .{"grep"},
});

/// True when a unified bare-global tool (`read`, `edit`, `grep`, `run`) is backed by a
/// callable catalog tool in `tools`. Returns true for non-catalog helpers.
fn unified_tool_available(tools: []const catalog_module.Tool, name: []const u8) bool {
    const Unified = enum { read, edit, grep, run };
    const kind = std.meta.stringToEnum(Unified, name) orelse return true;
    return switch (kind) {
        .read => if (discovery_tool(tools, "read")) |t| t.nested_refusal == null else false,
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
    const canonical = SIGNATURE_ALIAS.get(name) orelse name;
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
    if (prompts.example(name)) |ex| return ex;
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

/// Synthesizes a compact copy-paste Lua call `text(<name>{req1=..., ...})` from a tool's
/// JSON schema required fields (or up to 2 optional fields when none are required).
fn synthesize_tool_example(
    arena: Allocator,
    tool: catalog_module.Tool,
) Allocator.Error!?[]const u8 {
    const call_name = if (catalog_module.mcp_display_parts(tool.name, tool.description)) |disp|
        try arena.print("mcp.{s}.{s}", .{ disp.server, disp.member })
    else
        tool.name;
    const parsed = try parse_schema(arena, tool.schema_json);
    const fields = (try schema_fields_of(arena, parsed)) orelse
        return try arena.print("text({s}{{}})", .{call_name});
    var w: std.ArrayList(u8) = .empty;
    try w.print(arena, "text({s}{{", .{call_name});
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
    const lookup_name = SIGNATURE_ALIAS.get(name) orelse name;
    const known = if (!unified_tool_available(tools, lookup_name))
        null
    else
        help.SIGNATURES.get(lookup_name);
    var report: Report = .empty;
    if (known) |text| {
        try report.appendSlice(arena, text);
    } else if (discovery_tool(tools, lookup_name)) |tool| {
        try tool_signature(arena, tool, &report);
    } else return .{ .missing = try unknown_tool_text(arena, lookup_name) };

    const helper_args = help.ARGUMENTS.has(name) or help.ARGS_OF.has(name);
    const returns = help.RETURNS.has(name);
    if (returns or helper_args) {
        try report.appendSlice(arena, try prompt_texts.render_alloc(
            arena,
            prompt_texts.get(.codemode, .data_pointer),
            &.{.{ .name = "name", .text = name }},
        ));
    }
    const WORKFLOW_GUIDE_NAMES = std.StaticStringMap(void).initComptime(.{
        .{ "workflow", {} },
        .{ "workflow.start", {} },
        .{ "workflow.run", {} },
        .{ "workflow.resume", {} },
        .{ "workflow.patch", {} },
    });
    if (WORKFLOW_GUIDE_NAMES.has(name)) {
        try report.appendSlice(arena, prompt_texts.get(.codemode, .workflow_guide));
    }
    try report.appendSlice(arena, @import("root_signature.zig").of(name));
    return .{ .text = report.items };
}

fn tool_signature(arena: Allocator, tool: catalog_module.Tool, report: *Report) Allocator.Error!void {
    if (tool.nested_refusal) |reason| return report.print(arena, "{s}: {s}", .{ tool.name, reason });
    if (catalog_module.mcp_display_parts(tool.name, tool.description)) |disp| {
        try report.print(arena, "mcp.{s}.{s}(args:", .{ disp.server, disp.member });
    } else {
        try report.print(arena, "{s}(args:", .{tool.name});
    }
    try schema_type(arena, try parse_schema(arena, tool.schema_json), 0, report);
    try report.appendSlice(arena, ", options?:{structured?:boolean}) -> string (default) | ");
    if (help.STRUCTURED.get(tool.name)) |structured| {
        try report.appendSlice(arena, structured);
    } else {
        try report.appendSlice(arena, "{text:string, metadata?:{outcome?:string, count?:integer, " ++
            "task_id?:string|integer, mail_id?:string|integer, reply_to?:string|integer, plan?:integer}");
        try report.append(arena, '}');
    }
    try report.appendSlice(arena, " (structured=true); errors raise.");
    // Only coordination tools add their description; a native tool's form is the call alone.
    const ToolInfo = enum { subagent, msg, claim, read_link };
    if (std.meta.stringToEnum(ToolInfo, tool.name)) |_| {
        try report.print(arena, "\n{s}", .{tool.description});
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
    const name = try text_of(ev, v);
    const args_of = help.ARGS_OF.get(name);
    const want = args_of orelse name;
    const tool = if (discovery_tool(c.context.catalog, want)) |entry|
        (if (entry.nested_refusal == null) entry else null)
    else
        null;
    const helper_args = if (!unified_tool_available(c.context.catalog, name))
        null
    else
        help.ARGUMENTS.get(name);
    const is_helper = helper_args != null or args_of != null or tool == null;
    const has_help = helper_args != null or args_of != null or
        (unified_tool_available(c.context.catalog, name) and help.SIGNATURES.has(name));
    if (is_helper and !has_help) {
        if (!value.truthy(get(ev, ev.globals, name))) return eval.throw(ev, try ev.arena.print(
            "contract: unknown tool or helper {s}; help(\"<topic>\") searches the tools and helpers",
            .{name},
        ));
    }

    const out = try new_table(ev);
    const data = try new_table(ev);
    var report: Report = .empty;
    if (helper_args) |arguments| {
        try helper_arguments(ev, data, name, arguments, &report);
    } else {
        const has_schema = if (tool) |t| try tool_arguments(ev, data, name, t, args_of != null, &report) else false;
        if (!has_schema) {
            try put(ev, data, "unknown", bool_value(true));
            try report.print(ev.arena, "{s} args: unknown (signature(\"{s}\") describes them)\n", .{ name, name });
        }
    }
    const own_returns = help.RETURNS.get(name);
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
    try put(ev, data, "strict", bool_value(!arguments.lenient));
    try put(ev, data, "lenient", bool_value(arguments.lenient));
    const variants = try new_list(ev);
    var types_table: ?TableId = null;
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
        const has_types = variant.types.len == variant.fields.len and variant.types.len > 0;
        if (has_types and types_table == null) types_table = try new_table(ev);
        for (variant.fields, 0..) |field, field_index| {
            if (field_index > 0) try report.appendSlice(ev.arena, ", ");
            try report.appendSlice(ev.arena, field);
            if (variant.required) |fields| {
                if (!contains_text(fields, field)) try report.append(ev.arena, '?');
            }
            if (has_types) {
                const field_type = variant.types[field_index];
                try report.print(ev.arena, ":{s}", .{field_type});
                try put_text(ev, types_table.?, field, field_type);
            }
        }
        try report.appendSlice(ev.arena, "}\n");
    }
    if (types_table) |tt| try put(ev, data, "types", value.table_value(tt));
    try put(ev, data, "variants", value.table_value(variants));
}

fn tool_arguments(ev: *Eval, data: TableId, name: []const u8, tool: catalog_module.Tool, args_of: bool, report: *Report) LuaFailure!bool {
    const target = catalog_module.CallName.decode(tool.name);
    const schema = try parse_schema(ev.arena, tool.schema_json);
    const fields = try schema_fields_of(ev.arena, schema) orelse return false;
    const source = if (args_of)
        try ev.arena.print("{s} schema", .{tool.name})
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
    const strict = tool.strict or (target == .builtin and target.builtin == .read);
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
    try eval.force_all_lazy(ev);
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
    ).kind == .nil and get(ev, t.u.t, "path").kind == .nil) {
        t = try paths_table(ev, t);
    } else if (is_table(ev, t) and at(ev, t.u.t, 1).kind != .nil) {
        const why = "check: every argument needs a name, as in {path=\"a\", lines={1, 10}}; " ++
            "a value without name= was given";
        const why_val = try value.str_copy(&ev.o, ev.arena, why);
        const err_tbl = try new_table(ev);
        try put(ev, err_tbl, "ok", value.FALSE);
        try put(ev, err_tbl, "report", why_val);
        try put(ev, err_tbl, "text", why_val);
        try put(ev, err_tbl, "items", value.table_value(try new_list(ev)));
        return lib.ret1(ev, text_result(ev, err_tbl));
    }
    if (is_table(ev, t)) {
        const named = try c.named(t);
        const raw_paths = get(ev, named, "paths");
        const path_alias = get(ev, named, "path");
        const paths = if (raw_paths.kind != .nil) raw_paths else path_alias;
        if (paths.kind == .string) {
            const list = try new_list(ev);
            try set_at(ev, list, 1, paths);
            t = try paths_table(ev, value.table_value(list));
        } else if (path_alias.kind != .nil) {
            t = try paths_table(ev, paths);
        } else {
            t = value.table_value(named);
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
            if (enriched.ptr != report.ptr and enriched.len > report.len) {
                report_value = try value.str_copy(&ev.o, ev.arena, enriched);
                if (c.context.note_snippet_reads) |note_cb| {
                    try note_cb(ev, enriched[report.len..]);
                }
            }
        }
    }
    var items = try get_field(ev, r, "items");
    if (!is_table(ev, items)) items = try check_items_value(ev, parsed_items);
    try record_step(c, .{
        .kind = .check,
        .cmd = "check",
        .ok = ok,
        .exit = if (ok) 0 else 1,
        .ran = true,
    });
    const out = try new_table(ev);
    try put(ev, out, "ok", bool_value(ok));
    try put(ev, out, "report", report_value);
    try put(ev, out, "text", report_value);
    try put(ev, out, "items", items);
    return lib.ret1(ev, text_result(ev, out));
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
    try eval.force_all_lazy(ev);
    return lua_runner(ev, args, f, .tests);
}

/// headless{scripts=, seconds=} or headless('script'): the project's headless runner.
fn lua_headless(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_runner(ev, args, f, .headless);
}

/// The additional names for the test name filter.
const FilterAlias = enum { filter, only, run, filters };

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
            for ([_][]const u8{ "filter", "only", "run", "filters" }) |alias| {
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
        seconds = either(get(ev, checked, "seconds"), get(ev, checked, "timeout"));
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
    const r = (try c.context.checks.resolve_runner(arena, kind)) orelse {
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
    if (report.listed.len > 0) {
        const passed_names = try new_list(ev);
        for (report.listed, 1..) |entry, idx| {
            try set_at(ev, passed_names, @intCast(idx), try value.str_copy(&ev.o, ev.arena, entry.name));
        }
        try put(ev, out, "passed_names", value.table_value(passed_names));
    }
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
            const before_len = summary_text.len;
            summary_text = try test_report.attach_snippets(
                arena,
                io,
                c.context.root,
                summary_text,
                report,
                test_report.FAILURES_SHOWN_MAX,
            );
            if (summary_text.len > before_len) {
                if (c.context.note_snippet_reads) |note_cb| {
                    try note_cb(ev, summary_text[before_len..]);
                }
            }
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
    var commits: std.hash_map.String([]const u8) = .empty;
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
    const seconds = truthy_or_nil(either(get(ev, t, "seconds"), get(ev, t, "timeout")));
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
/// The longest wait of one run{job=, wait=} call of gate.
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
            "\ngate{{job={s}}} waits for it again (wait=N, {d} s by default); run{{job={s}, " ++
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

/// One run{job=, wait=} call of gate: at most GATE_BG_WAIT_MAX s.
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
        "read({s}): this is the last line of a run result (its exit and time), not " ++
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
    timeout,
    check,
    fmt,
    tests,
    filters,
    names,
    packages,
    base,
    dir,
    cwd,
    path,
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
    const dir_v = either(
        either(get(ev, list_t, "dir"), get(ev, list_t, "cwd")),
        get(ev, list_t, "path"),
    );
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
        const v = (try lua_scalar_to_str(ev, next.v)) orelse
            return c.failf("steps: env.{s} must be a string, number, or boolean", .{k});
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
    const default_seconds = either(get(ev, list_t, "seconds"), get(ev, list_t, "timeout"));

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
                    // A name filter that matched no test ran nothing: exit 0 is not a pass.
                    const none_ran = res.ok and filters.items.len > 0 and
                        report.passed == 0 and report.failed == 0 and
                        report.ok_uncounted == 0 and report.cached == 0;
                    const step_ok = res.ok and !none_ran and
                        report.failed == 0 and report.leaks.len == 0;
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
                    const flines = if (none_ran) none: {
                        const why = try arena.print("0 tests ran: {s}: {s}", .{
                            test_report.NO_MATCH,
                            try std.mem.join(arena, ", ", filters.items),
                        });
                        try put_text(ev, row, "error", why);
                        const one = try arena.alloc([]const u8, 1);
                        one[0] = why;
                        break :none one;
                    } else if (!step_ok)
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
                .seconds, .timeout, .dir, .cwd, .path, .env, .keep_going, .wait => {},
                else => return c.failf("steps: unknown field {s}; {s}", .{ k, usage }),
            }
        } else {
            switch (field) {
                .check, .fmt, .tests, .filters, .names, .packages, .base => has_lane_field = true,
                .seconds, .timeout, .dir, .cwd, .path, .env, .keep_going, .wait, .job => {},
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
    const default_seconds = either(get(ev, list.u.t, "seconds"), get(ev, list.u.t, "timeout"));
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
    const seconds_value = either(
        either(get(ev, t, "seconds"), get(ev, t, "timeout")),
        value.int_value(120),
    );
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
    const command = either(get(ev, t, "command"), get(ev, t, "cmd"));
    const pid = get(ev, t, "pid");
    const pattern = either(get(ev, t, "match"), get(ev, t, "pattern"));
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

/// wait_for{job=ID, match?, fail?, progress?, idle_seconds?, max_seconds?, path?}: the owned
/// background job gives its identity, its end, its run time and its output file (run{job=,
/// status_only=true}). When match is omitted, waits until the job finishes (or fails/times out);
/// otherwise the log at `path`, else that file, is read for match and fail. Progress counts only
/// as the integer that the `progress` regex captures, and only when it grows.
fn wait_job(c: Call, t: TableId, seconds: i64, every: f64) LuaFailure![]const Value {
    const ev = c.ev;
    const id = get(ev, t, "job");
    const pattern = either(get(ev, t, "match"), get(ev, t, "pattern"));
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
    if (pattern.kind != .nil and (pattern.kind != .string or pattern.n == 0)) return c.fail(
        "wait_for: match must be a nonempty string",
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
    const match_text: ?[]const u8 = if (pattern.kind == .nil) null else try text_of(ev, pattern);
    const fail_text: ?[]const u8 = if (fail_pattern.kind == .nil) null else try text_of(
        ev,
        fail_pattern,
    );
    const progress_text: ?[]const u8 = if (no_progress) null else try text_of(ev, progress);
    // Invalid expressions fail before the wait, also when the log is absent.
    if (regex) {
        if (match_text) |x| _ = try regex_find(c, "", x);
        if (fail_text) |x| _ = try regex_find(c, "", x);
    }
    if (progress_text) |x| _ = try regex_find(c, "", x);
    var job = try job_status(c, id, null);
    const start_ms = number_of(try get_field(ev, job, "ms")) orelse return c.fail(
        "wait_for: the job's status has no ms",
    );
    const given = get(ev, t, "path");
    const needs_log = match_text != null or fail_text != null or progress_text != null or
        given.kind != .nil;
    var path: ?[]const u8 = null;
    var raw_path: ?[]const u8 = null;
    var from_job_spill = false;
    if (needs_log) {
        const has_given = given.kind == .string and given.n > 0;
        const path_value = if (has_given) given else try get_field(
            ev,
            job,
            "spill",
        );
        if (path_value.kind != .string or path_value.n == 0) return c.fail(
            "wait_for: job has no output path; give path explicitly",
        );
        const raw = try text_of(ev, path_value);
        raw_path = raw;
        from_job_spill = !has_given;
        path = try quote(ev.arena, raw);
    }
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
        var log: []const u8 = "";
        var state: JobState = undefined;
        if (needs_log) {
            log = try job_log(c, path.?, raw_path.?, from_job_spill, max_secs, elapsed);
            const observed = try job_status(c, id, null);
            elapsed = @max(elapsed, try seconds_since(c, observed, start_ms));
            const was_running = try job_state_of(c, job) == .running;
            job = observed;
            state = try job_state_of(c, job);
            // One more read after an end that raced the first one.
            if (was_running and state != .running) {
                log = try job_log(c, path.?, raw_path.?, from_job_spill, max_secs, elapsed);
            }
            // A line still being written is no match and no progress.
            if (state == .running) log = log[0..if (std.mem.findScalarLast(
                u8,
                log,
                '\n',
            )) |nl| nl + 1 else 0];
        } else {
            state = try job_state_of(c, job);
        }
        var line: ?[]const u8 = null;
        var failure: ?[]const u8 = null;
        if (needs_log) {
            var it: LineIter = .{ .s = log };
            while (it.next()) |l| {
                if (fail_text) |x| {
                    if (try holds(c, l, x, regex)) failure = utf8_cut(l, WAIT_DIAG_BYTES);
                }
                if (match_text) |m| {
                    if (line == null and try holds(c, l, m, regex)) line = utf8_cut(
                        l,
                        WAIT_DIAG_BYTES,
                    );
                }
            }
        }
        const native_failure = state != .running and state != .exited;
        if (progress_text) |x| {
            if (!native_failure and failure == null) {
                var it: LineIter = .{ .s = log };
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
            if (!needs_log) {
                const spill_val = try get_field(ev, job, "spill");
                if (spill_val.kind == .string and spill_val.n > 0) {
                    const raw_spill = try text_of(ev, spill_val);
                    const spill_path = try quote(ev.arena, raw_spill);
                    log = try job_log(c, spill_path, raw_spill, true, max_secs, elapsed);
                }
            }
            const why = @tagName(outcome);
            const tail_log = log[log.len -| WAIT_DIAG_BYTES..];
            const tail_text = try last_lines(ev.arena, tail_log, WAIT_DIAG_LINES);
            const exit_value = try get_field(ev, job, "exit");
            const out = try new_table(ev);
            const found = outcome == .matched or
                (match_text == null and outcome == .producer_exited);
            try put(ev, out, "found", bool_value(found));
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

/// run{job=, wait=, status_only=true}: the job's state; it stays the job's owner's to read.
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
/// When `from_job_spill` is true (the path came from the owned job's own `spill` field), a bash
/// refusal (e.g. `.ymir` / private project lock inside an isolated worktree) falls back to the
/// authorized `read_file` channel so the job's own spill log remains readable without bypassing
/// read policy for arbitrary caller-supplied paths.
fn job_log(
    c: Call,
    path: []const u8,
    raw_path: []const u8,
    from_job_spill: bool,
    max_secs: f64,
    elapsed: f64,
) LuaFailure![]const u8 {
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
    var log: []const u8 = "";
    if (exit.kind != .int or exit.u.i != 0) {
        if (from_job_spill) {
            const file = try c.context.read_file(ev, raw_path);
            if (file.err.len == 0 and !file.binary) {
                log = file.content;
            } else {
                return c.failf(
                    "wait_for: cannot read producer log: {s}",
                    .{try text_of(ev, try get_field(ev, r, "text"))},
                );
            }
        } else {
            return c.failf(
                "wait_for: cannot read producer log: {s}",
                .{try text_of(ev, try get_field(ev, r, "text"))},
            );
        }
    } else {
        log = try text_of(ev, either(try get_field(ev, r, "output"), try get_field(ev, r, "text")));
        const spill = try get_field(ev, r, "spill");
        if (spill.kind == .string) {
            const file = try c.context.read_file(ev, try text_of(ev, spill));
            if (file.err.len == 0 and !file.binary) log = file.content;
        }
    }
    if (log.len > WAIT_WINDOW_BYTES) {
        log = log[log.len -| WAIT_WINDOW_BYTES..];
        const nl = std.mem.findScalar(u8, log, '\n') orelse (log.len -| 1);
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

/// One row of query{from="procs"}: pid, parent, elapsed time, resident KB, job and command.
const ProcRow = struct {
    pid: ?i64 = null,
    ppid: ?i64 = null,
    etime: ?[]const u8 = null,
    rss_kb: ?i64 = null,
    job: ?i64 = null,
    cmd: []const u8 = "",
};

/// The text holds one of the `|`-separated parts of `match`.
fn command_holds(command: []const u8, match: []const u8) bool {
    var parts = std.mem.splitScalar(u8, match, '|');
    while (parts.next()) |part| {
        if (part.len != 0 and std.mem.find(u8, command, part) != null) return true;
    }
    return false;
}

/// procs{match, regex} or procs(text): the processes of this user whose command holds the
/// text, each with the number of the session's job it runs under.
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
        pattern = either(get(ev, t, "match"), get(ev, t, "pattern"));
        regex = value.truthy(get(ev, t, "regex"));
    }
    const pattern_text = try tostring(ev, pattern);
    if (regex and c.context.re_find.kind == .nil) return c.fail("procs: regex=true needs re.find");
    const link = c.context.coordination orelse
        return c.fail("procs: not available in this server yet");
    // The query lists the processes natively: no ps output to cut. A regex reads them all.
    const query_match = if (pattern.kind == .nil or regex) "" else pattern_text;
    const request = try ev.arena.print(
        "{{\"from\":\"procs\",\"match\":{f},\"limit\":{d}," ++
            "\"select\":[\"pid\",\"ppid\",\"etime\",\"rss_kb\",\"job\",\"cmd\"]}}",
        .{ std.json.fmt(query_match, .{}), PROCS_MAX },
    );
    const r = try link.call(link.context, ev.arena, .db, request, c.context.stop, null);
    if (r.failed) return c.failf("procs: {s}", .{r.text});
    const parsed = std.json.parseFromSliceLeaky(
        struct { rows: []const ProcRow = &.{} },
        ev.arena,
        if (r.details_json.len == 0) "{}" else r.details_json,
        .{ .ignore_unknown_fields = true },
    ) catch return c.fail("procs: the process list is not readable");
    const items = try new_list(ev);
    var count: usize = 0;
    var rows: std.ArrayList(u8) = .empty;
    try rows.appendSlice(ev.arena, "    pid    ppid      elapsed       rss  job  command");
    for (parsed.rows) |row| {
        if (count >= PROCS_MAX) break;
        var hit = pattern.kind == .nil;
        if (!hit and regex) {
            const command_value = try value.str_copy(&ev.o, ev.arena, row.cmd);
            const pattern_value = try value.str_copy(&ev.o, ev.arena, pattern_text);
            const found = try eval.call_value(
                ev,
                c.context.re_find,
                &.{ command_value, pattern_value },
            );
            hit = found.len > 0 and found[0].kind != .nil;
        }
        if (!hit and !regex) hit = command_holds(row.cmd, pattern_text);
        if (!hit) continue;
        const pid = row.pid orelse continue;
        const etime = row.etime orelse "";
        const rss: u64 = @intCast(@max(0, row.rss_kb orelse 0));
        const parent: u64 = @intCast(@max(0, row.ppid orelse 0));
        const job = if (row.job) |number| try ev.arena.print("b{d}", .{number}) else "-";
        const item = try new_table(ev);
        try put(ev, item, "pid", value.int_value(pid));
        try put(ev, item, "ppid", value.int_value(@intCast(parent)));
        try put_text(ev, item, "etime", etime);
        try put(ev, item, "rss_kb", value.int_value(@intCast(rss)));
        if (row.job != null) try put_text(ev, item, "job", job);
        try put_text(ev, item, "command", row.cmd);
        count += 1;
        try set_at(ev, items, @intCast(count), value.table_value(item));
        try rows.print(
            ev.arena,
            "\n{d:>7}{d:>8}{s:>13}{d:>9} KB  {s:<3}  {s}",
            .{ @as(u64, @intCast(@max(0, pid))), parent, etime, rss, job, row.cmd },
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
        const dir_v = either(get(ev, t, "dir"), get(ev, t, "path"));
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

/// The helpers that give the facts of one path.
const Facts = enum {
    stat,
    disk_free,

    fn usage(facts: Facts) []const u8 {
        return switch (facts) {
            .stat => "stat{path=\"src/main.zig\"}",
            .disk_free => "disk_free{path?=\".\"}",
        };
    }

    /// The helper runs without a path.
    fn path_optional(facts: Facts) bool {
        return switch (facts) {
            .stat => false,
            .disk_free => true,
        };
    }
};

/// The one named field of a facts helper.
const FACTS_FIELDS = [_][]const u8{"path"};

/// The `path` of a facts helper's argument: `NAME{path=...}` or `NAME("...")`; "" when the
/// helper may go without one. A table with an unknown field fails with every problem.
fn facts_path(ev: *Eval, args: []const Value, facts: Facts) LuaFailure![]const u8 {
    const usage = facts.usage();
    const optional = facts.path_optional();
    const given = lib.arg(args, 0);
    const accepted: []const []const u8 = if (facts == .disk_free)
        &.{ "path", "dir" }
    else
        &FACTS_FIELDS;
    if (given.kind == .table) {
        var problems: std.ArrayList([]const u8) = .empty;
        try tool_fields.unknown_fields(ev, given.u.t, accepted, &problems);
        if (problems.items.len > 0) {
            if (!optional and get(ev, given.u.t, "path").kind == .nil and
                at(ev, given.u.t, 1).kind == .nil)
            {
                try problems.append(ev.arena, "path is required");
            }
            return eval.throw(
                ev,
                try tool_fields.refusal_named(
                    ev.arena,
                    @tagName(facts),
                    problems.items,
                    &FACTS_FIELDS,
                ),
            );
        }
    }
    const path_value = switch (given.kind) {
        .string => given,
        // NAME{"..."}: the one positional value is the path.
        .table => either(if (facts == .disk_free)
            either(get(ev, given.u.t, "path"), get(ev, given.u.t, "dir"))
        else
            get(ev, given.u.t, "path"), at(ev, given.u.t, 1)),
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
    // The sandbox's hide list and home secrets hold with the policy off too.
    try codemode.access_guard(ev, .read, raw);
    if (checked.resolved_path.len > 0) return checked.resolved_path;
    return platform_paths.tool_path(ev.arena, context.root, context.home_env, raw);
}

fn int_of(n: i128) Value {
    return value.int_value(std.math.cast(i64, n) orelse std.math.maxInt(i64));
}

/// stat{path=...}: {path, exists, found, kind, size, mtime_ns, is_dir, is_file, text} of the
/// path itself (a link is not followed), after the read policy check. A missing path is
/// exists=false (found is the same value); a refused path raises.
fn lua_stat(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const context = context_of(ev, f);
    const raw = try facts_path(ev, args, .stat);
    const io = context.io orelse return eval.throw(ev, "stat: no file access in this run");
    const checked = try facts_resolved(ev, context, "read", raw);
    const target = try stat_target(ev, context, io, raw, checked);
    const out = try new_table(ev);
    try put_text(ev, out, "path", raw);
    const info = std.Io.Dir.cwd().statFile(io, target, .{ .follow_symlinks = false }) catch |e|
        switch (e) {
            error.FileNotFound, error.NotDir => {
                try put(ev, out, "exists", bool_value(false));
                try put(ev, out, "found", bool_value(false));
                try put_text(ev, out, "kind", "");
                try put(ev, out, "size", int_of(0));
                try put(ev, out, "mtime_ns", int_of(0));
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
    try put(ev, out, "found", bool_value(true));
    try put_text(ev, out, "kind", kind);
    try put(ev, out, "size", int_of(info.size));
    try put(ev, out, "mtime_ns", int_of(info.mtime.nanoseconds));
    try put(ev, out, "is_dir", bool_value(info.kind == .directory));
    try put(ev, out, "is_file", bool_value(info.kind == .file));
    const line = try ev.arena.print("{s}: {s}, {d} bytes", .{ raw, kind, info.size });
    try put_text(ev, out, "text", line);
    return lib.ret1(ev, text_result(ev, out));
}

fn lua_chmod(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_ops.run_lua(ev, .chmod, args, c.root, c.home_env, c.io);
}

fn lua_ln(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_ops.run_lua(ev, .ln, args, c.root, c.home_env, c.io);
}

fn lua_touch(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_ops.run_lua(ev, .touch, args, c.root, c.home_env, c.io);
}

fn lua_du(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_utils.run_lua(ev, .du, args, c.root, c.path_env, c.home_env, c.io);
}

fn lua_sha256(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_utils.run_lua(ev, .sha256, args, c.root, c.path_env, c.home_env, c.io);
}

fn lua_which(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_utils.run_lua(ev, .which, args, c.root, c.path_env, c.home_env, c.io);
}

fn lua_diff(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_utils.run_lua(ev, .diff, args, c.root, c.path_env, c.home_env, c.io);
}

fn lua_tar(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_utils.run_lua(ev, .tar, args, c.root, c.path_env, c.home_env, c.io);
}

fn lua_unzip(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_utils.run_lua(ev, .unzip, args, c.root, c.path_env, c.home_env, c.io);
}

fn lua_mv(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_ops.run_lua(ev, .mv, args, c.root, c.home_env, c.io);
}

fn lua_cp(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_ops.run_lua(ev, .cp, args, c.root, c.home_env, c.io);
}

fn lua_mkdir(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_ops.run_lua(ev, .mkdir, args, c.root, c.home_env, c.io);
}

fn lua_rm(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c = context_of(ev, f);
    return fs_ops.run_lua(ev, .rm, args, c.root, c.home_env, c.io);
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
    const given = try facts_path(ev, args, .disk_free);
    if (VolumeFacts == void) return eval.throw(ev, "disk_free: not supported on this system");
    if (given.len == 0 and context.root.len == 0) {
        return eval.throw(ev, "disk_free: workspace root is unavailable");
    }
    const raw = if (given.len > 0) given else ".";
    // The volume's facts come from the path itself, as stat's do: the gate checks a read of
    // the path, not a listing of what is under it.
    const resolved = try facts_resolved(ev, context, "read", raw);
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
    if (!res.term.eql(.success)) return false;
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
    try eval.check_tainted_args(ev, args);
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

    // Execute via the shell tool (background=true, then wait up to 30 s) so admission,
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

/// The git argument table with cwd= as dir= (when dir is not given), show="REV" without
/// ":PATH" as rev= (when rev is not given) and limit= as log= (when log is no count: the count
/// of the verbs is the count of the log); t itself when none applies.
fn git_aliases(ev: *Eval, t: TableId) LuaFailure!TableId {
    const show = get(ev, t, "show");
    const log = get(ev, t, "log");
    const limit_val = get(ev, t, "limit");
    const n_val = get(ev, t, "n");
    const limit_as_log = limit_val.kind != .nil and (log.kind == .nil or log.kind == .bool);
    const n_as_log = !limit_as_log and n_val.kind != .nil and
        (log.kind == .nil or log.kind == .bool);
    const cwd_as_dir = get(ev, t, "cwd").kind != .nil and get(ev, t, "dir").kind == .nil;
    const ref_as_rev = get(ev, t, "ref").kind != .nil and get(ev, t, "rev").kind == .nil;
    const show_as_rev = !ref_as_rev and show.kind == .string and std.mem.findScalar(
        u8,
        value.as_str(&ev.o, show),
        ':',
    ) == null and get(ev, t, "rev").kind == .nil;
    if (!cwd_as_dir and !ref_as_rev and !show_as_rev and !limit_as_log and !n_as_log) return t;
    const copy = try new_table(ev);
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        var k = next.k;
        if (k.kind == .string) {
            const name = value.as_str(&ev.o, k);
            const field = std.meta.stringToEnum(GitAlias, name);
            if (field) |known| switch (known) {
                // The count takes the place of a log that is a flag.
                .log => if (limit_as_log or n_as_log) continue,
                .cwd => if (cwd_as_dir) {
                    k = try value.str_copy(&ev.o, ev.arena, "dir");
                },
                .ref => if (ref_as_rev) {
                    k = try value.str_copy(&ev.o, ev.arena, "rev");
                },
                .show => if (show_as_rev) {
                    k = try value.str_copy(&ev.o, ev.arena, "rev");
                },
                .limit => if (limit_as_log) {
                    k = try value.str_copy(&ev.o, ev.arena, "log");
                },
                .n => if (n_as_log) {
                    k = try value.str_copy(&ev.o, ev.arena, "log");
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
            "show {f}: give REV:PATH, as in show=\"HEAD~1:src/a.zig\"",
            .{std.json.fmt(show_spec, .{})},
        );
        try git_option_ref(c, rev);
        if (symbols) return git_show_symbols_command(c, g, value.as_str(&ev.o, show));
        const from = try git_count(c, t, "from", 1);
        if (c.structured) {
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
            log + @as(i64, @intFromBool(c.structured or files)),
            context,
            hunks,
            files,
            symbols,
            c.structured,
        );
        if (dir.kind != .string) return worktree;
        return std.mem.concat(arena, u8, &.{ try git_directory_check(ev, dir, g), worktree });
    }
    if (c.structured or files) {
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
    if (c.structured or filtered or files or symbols) {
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
/// checked fields. Always returns a text_result table with `{ok, exit, text, stdout, stderr}`
/// (plus any structured fields from git_state) so report mode and argv mode share one return shape.
fn git_tool(c: Call, t: TableId) LuaFailure![]const Value {
    const ev = c.ev;
    const r = try c.call_tool("git_state", value.table_value(t), true);
    const text = try text_of(ev, try get_field(ev, r, "text"));
    // The tool's refusal is the whole message: it takes no script position.
    if (!value.truthy(try get_field(ev, r, "ok"))) return eval.throw(ev, text);
    const decoded = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, text));
    const out = if (is_table(ev, decoded)) decoded.u.t else try new_table(ev);
    const report_v = if (is_table(ev, decoded))
        try get_field(ev, decoded, "text")
    else
        decoded;
    const report_s = if (report_v.kind == .string)
        try text_of(ev, report_v)
    else
        text;
    try put(ev, out, "ok", value.TRUE);
    try put(ev, out, "exit", value.int_value(0));
    try put_text(ev, out, "text", report_s);
    try put_text(ev, out, "stdout", report_s);
    try put_text(ev, out, "stderr", "");
    return lib.ret1(ev, text_result(ev, out));
}

/// git{...} gives text; git({...}, {structured=true}) also exposes the report's records.
fn lua_git(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    var c: Call = .of(ev, f);
    const opts = lib.arg(args, 1);
    if (is_table(ev, opts)) {
        c.structured = value.truthy(get(ev, opts.u.t, "structured"));
    }
    const first = lib.arg(args, 0);
    if (is_table(ev, first)) {
        if (try git_argv(ev, first.u.t)) |argv| return git_args(ev, args, first.u.t, argv);
    }
    const given = try wrapped(ev, first, null, null);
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
    const table = try new_table(ev);
    const report = try git_answer(c, t, output, names.items, if (c.structured) table else null);
    try put(ev, table, "ok", value.TRUE);
    try put(ev, table, "exit", value.int_value(0));
    try put_text(ev, table, "text", report);
    try put_text(ev, table, "stdout", report);
    try put_text(ev, table, "stderr", "");
    if (c.structured) try put_text(ev, table, "command", command);
    return lib.ret1(ev, text_result(ev, table));
}

/// The keys of the table of `git{args={...}}` and of its short form `git{"status", "-s"}`.
const GitArgsField = enum { args, dir, expect, always, structured };

const GIT_ARGS_NEXT = "Next step: git{args={\"status\", \"--short\"}, dir?} or " ++
    "git{\"status\", \"--short\"}";

/// The argv of `git{args={...}}` or of the short form `git{"status", "-s"}`; null when the
/// table asks for the report (`git{staged=true}`). Only `dir` and the call options go with it.
fn git_argv(ev: *Eval, t: TableId) LuaFailure!?[]const []const u8 {
    const named = get(ev, t, "args");
    const short = at(ev, t, 1).kind != .nil;
    if (named.kind == .nil and !short) return null;
    if (named.kind != .nil and (short or !is_table(ev, named))) {
        return eval.throw_at_caller(
            ev,
            "Error: git: args is one list of strings, the git subcommand first.\n" ++
                GIT_ARGS_NEXT,
        );
    }
    var key = NIL;
    while (value.table_next(&ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const name = value.as_str(&ev.o, next.k);
        if (std.meta.stringToEnum(GitArgsField, name) != null) continue;
        return eval.throw_at_caller(ev, try ev.arena.print(
            "Error: git: unknown field {s} with args; fields: args, dir.\n{s}",
            .{ name, GIT_ARGS_NEXT },
        ));
    }
    const list = if (short) t else named.u.t;
    // One item over the limit, so that the classifier names the limit.
    const count: usize = @intCast(@min(
        @max(value.raw_len(&ev.o, list), 0),
        git_ops.ARGS_MAX + 1,
    ));
    const argv = try ev.arena.alloc([]const u8, count);
    for (argv, 1..) |*slot, index| {
        const item = at(ev, list, @intCast(index));
        slot.* = switch (item.kind) {
            .string => try text_of(ev, item),
            .int => try ev.arena.print("{d}", .{item.u.i}),
            else => return eval.throw_at_caller(ev, try ev.arena.print(
                "Error: git: item {d} of args is not a string.\n{s}",
                .{ index, GIT_ARGS_NEXT },
            )),
        };
    }
    return argv;
}

/// `git{args={...}, dir?}`: git with this argv and no shell. The policy gate gets the argv and
/// classifies it; a call that writes or asks a remote runs in script order, as an edit does.
/// The result is `{ok, exit, text, stdout, stderr, truncated?}`, and it prints as its text.
fn git_args(
    ev: *Eval,
    args: []const Value,
    t: TableId,
    argv: []const []const u8,
) LuaFailure![]const Value {
    const class = switch (try git_ops.classify_args(ev.arena, argv)) {
        .ok => |class| class,
        .err => |why| return eval.throw_at_caller(ev, why),
    };
    const dir_value = get(ev, t, "dir");
    if (dir_value.kind != .nil and dir_value.kind != .string) {
        return eval.throw_at_caller(
            ev,
            "Error: git: dir is a folder path.\n" ++
                "Next step: git{args={\"status\"}, dir=\"path/to/repo\"}",
        );
    }
    const dir = if (dir_value.kind == .string) try text_of(ev, dir_value) else "";
    const gate = try new_table(ev);
    try put(ev, gate, "args", try text_list(ev, argv));
    if (dir.len > 0) try put_text(ev, gate, "dir", dir);
    const gate_json = try json.encode(ev, &.{value.table_value(gate)});
    if (try codemode.git_op_gate(ev, gate_json)) |why| return eval.throw(ev, why);
    var effect_idx: ?u32 = null;
    if (class.might_mutate() or class.is_network()) {
        try eval.check_tainted_args(ev, args);
        effect_idx = try codemode.before_git_effect(ev, "git");
    }
    const git = switch (try codemode.git_direct_op(ev, dir, !class.might_mutate())) {
        .git => |g| g,
        .refused => |why| {
            if (effect_idx) |idx| codemode.finish_git_effect(ev, idx, true);
            return eval.throw_at_caller(ev, why);
        },
    };
    const res = try git_ops.execute_args(ev.arena, git.io, git.env, git.dir, null, argv);
    if (effect_idx) |idx| codemode.finish_git_effect(ev, idx, !res.ok);
    const out = try new_table(ev);
    try put(ev, out, "ok", bool_value(res.ok));
    try put(ev, out, "exit", value.int_value(res.exit));
    try put_text(ev, out, "text", res.text);
    try put_text(ev, out, "stdout", res.stdout);
    try put_text(ev, out, "stderr", res.stderr);
    if (res.truncated) try put(ev, out, "truncated", bool_value(true));
    return lib.ret1(ev, text_result(ev, out));
}

/// `__call` metamethod on the global `git` table: strips `self` (`args[0]`) and delegates to
/// `lua_git` (or its `lua_entry` wrapper), keeping `git{...}` 100% backward compatible.
fn lua_git_call(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    try eval.force_all_lazy(ev);
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    const target = vals[0].u.func;
    const builtin = ev.o.natives.items(.builtin)[ev.o.native_index(@backingInt(target))];
    const forwarded = if (args.len > 0) args[1..] else &.{};
    return builtin(ev, forwarded, target);
}

/// `__index` of the global `git` table. `git` has no verb methods: a script that reads
/// `git.log` gets the call form to use, and no git runs.
fn lua_git_index(ev: *Eval, args: []const Value, _: FuncId) LuaFailure![]const Value {
    const key = lib.arg(args, 1);
    if (key.kind != .string) return lib.ret1(ev, NIL);
    const name = try ev.arena.dupe(u8, value.as_str(&ev.o, key));
    std.mem.replaceScalar(u8, name, '_', '-');
    return eval.throw_at_caller(ev, try ev.arena.print(
        "Error: git.{s} does not exist: git takes the git command line as a list.\n" ++
            "Next step: git{{\"{s}\", ...}} or git{{args={{\"{s}\", ...}}, dir=\"path/to/repo\"}}",
        .{ value.as_str(&ev.o, key), name, name },
    ));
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
    const out = if (c.structured) try new_table(ev) else null;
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
    const out = try new_table(ev);
    if (c.structured) {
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
    }
    try put(ev, out, "ok", value.TRUE);
    try put(ev, out, "exit", value.int_value(0));
    try put_text(ev, out, "text", text);
    try put_text(ev, out, "stdout", text);
    try put_text(ev, out, "stderr", "");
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
    "query, q, text, in, scope, limit, k, n";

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
/// are query, k= and n= limit; in= a string is a list of one, and scope= is in=.
const SEARCH_IN_TWICE = "search: [\"in\"] and scope are the same field and they are not the " ++
    "same. Next step: give one of them, search{query=\"...\", scope=\"lessons\"}";
fn lua_search(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const named = try c.named_noted(try wrapped(ev, lib.arg(args, 0), "query", null));
    const t = named.table;
    const query = search_query(ev, t);
    if (!search_has_query(ev, t)) return c.fail(SEARCH_NEEDS_QUERY);
    const out = try new_table(ev);
    try put(ev, out, "query", query);
    const in = get(ev, t, "in");
    const scope = get(ev, t, "scope");
    if (in.kind != .nil and scope.kind != .nil) {
        const first = try ev.arena.dupe(u8, try json.encode(ev, &.{try list_of(ev, in)}));
        const second = try json.encode(ev, &.{try list_of(ev, scope)});
        if (!std.mem.eql(u8, first, second)) return c.fail(SEARCH_IN_TWICE);
    }
    try put(ev, out, "in", try list_of(ev, either(in, scope)));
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
        try put(ev, out, "limit", either(get(ev, t, "limit"), get(ev, t, "n")));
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
    try eval.check_tainted_args(ev, args);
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

/// claim's argument table: a string or a list is paths; path= / paths= a string is a list of one.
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
    const raw_paths = get(ev, given.u.t, "paths");
    const paths = if (raw_paths.kind != .nil) raw_paths else get(ev, given.u.t, "path");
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
    try std.testing.expect(is_coordination(.msg));
    try std.testing.expect(!is_coordination(.pick));
}
