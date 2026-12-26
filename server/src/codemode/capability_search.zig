//! Fuzzy capability search (`help("...")`) across codemode built-ins, MCP tools, and plugins.
//! Ranks candidates by query intent with bounded top-K output and compact copy-paste Lua snippets
//! without any `tools.` prefix.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Default number of ranked capabilities returned for a non-empty query.
pub const DEFAULT_TOP_K: usize = 5;
/// Hard ceiling on returned capabilities per search call.
pub const MAX_TOP_K: usize = 10;
/// Maximum byte length of one formatted capability entry.
pub const MAX_ENTRY_CHARS: usize = 500;
/// Maximum accepted query byte length.
pub const MAX_QUERY_BYTES: usize = 256;
/// Maximum tokens extracted from a single search query.
pub const MAX_QUERY_TOKENS: usize = 16;
/// Maximum capabilities scanned in one search call.
pub const MAX_CATALOG_ENTRIES: usize = 1024;
/// Maximum fallback suggestions emitted on zero matches.
pub const MAX_SUGGESTIONS: usize = 3;
/// Maximum token length considered for bounded edit-distance scoring.
const MAX_EDIT_TOKEN_BYTES: usize = 32;
/// Minimum score required for an entry to count as a match (not a fallback suggestion).
const MIN_MATCH_SCORE: u32 = 45;

/// Closed-set capability source kind.
pub const CapabilityKind = enum(u8) {
    builtin,
    mcp,
    plugin,
};

pub const ParseKindError = error{
    UnknownCapabilityKind,
};

/// Parses a closed-set `CapabilityKind` string (`builtin`, `mcp`, `plugin`).
pub fn parse_capability_kind(raw: []const u8) ParseKindError!CapabilityKind {
    return std.meta.stringToEnum(CapabilityKind, raw) orelse error.UnknownCapabilityKind;
}

/// Metadata for one searchable codemode capability.
pub const CapabilityEntry = struct {
    name: []const u8,
    kind: CapabilityKind,
    summary: []const u8,
    signature: []const u8,
    example: []const u8,
    tags: []const []const u8 = &.{},
    args: []const []const u8 = &.{},
};

/// Search filters and result bounds for `search_capabilities`.
pub const SearchOptions = struct {
    kind: ?CapabilityKind = null,
    limit: usize = DEFAULT_TOP_K,
};

/// Ranked reference to one entry in the caller's catalog slice.
pub const ScoredMatch = struct {
    index: usize,
    score: u32,
};

/// Owned result of `search_capabilities`.
pub const SearchResult = struct {
    matches: []ScoredMatch,
    suggestions: []ScoredMatch,
    total_considered: usize,
    truncated: bool,

    pub fn deinit(self: *SearchResult, gpa: Allocator) void {
        if (self.matches.len > 0) gpa.free(self.matches);
        if (self.suggestions.len > 0) gpa.free(self.suggestions);
        self.* = undefined;
    }
};

pub const SearchError = Allocator.Error || error{
    QueryTooLong,
    TooManyCapabilities,
};

/// Returns true when `name` is already documented as a built-in capability entry.
pub fn has_builtin(name: []const u8) bool {
    for (BUILTIN_CAPABILITIES) |entry| {
        if (entry.kind == .builtin and std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

/// Canonical built-in capability catalog with zero `tools.` prefixes in snippets.
pub const BUILTIN_CAPABILITIES = [_]CapabilityEntry{
    .{
        .name = "files",
        .kind = .builtin,
        .summary = "List workspace files and directories (depth=1 adds dirs). Returns Collection ({rows, count, total, totals, more, qid, text}); chain :where/:select/:sort_by/:take/:agg.",
        .signature = "files{path?, glob?, depth?}",
        .example = "local f = files{path=\"src\", depth=1}",
        .tags = &.{ "files", "dirs", "list", "find", "ls", "glob", "tree" },
        .args = &.{ "path", "glob", "depth" },
    },
    .{
        .name = "symbols",
        .kind = .builtin,
        .summary = "AST query for symbol definitions (line..end_line), references, callers (snippet), imports, or calls without comment/string noise. Returns Collection; chain :where/:select/:agg/:rename.",
        .signature = "symbols{kind?=\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", path?, glob?, name?, match?, body?, context?, lang?}",
        .example = "local r = symbols{path=\"src\", name={\"parse\",\"format\"}, body=true}",
        .tags = &.{
            "symbols", "defs", "refs", "callers", "imports", "calls", "ast", "body", "qid",
        },
        .args = &.{
            "kind", "path", "glob", "name", "match", "body", "context", "lang",
        },
    },
    .{
        .name = "db",
        .kind = .builtin,
        .summary = "Query SQLite databases (target=\"session\"|\"project\"|\"planner\"|\"ymir\"|path) and Ymir entities (sessions, runs, reports, handoffs, plans, backlog, lessons, commits, procs). Returns Collection; chain :where/:select/:sort_by/:take/:agg.",
        .signature = "db{target?, from?, sql?, args?, of?, schema?}",
        .example = "local r = db{from=\"backlog\"}:where{state=\"open\"}:take(20)",
        .tags = &.{ "db", "sqlite", "sql", "select", "schema", "sessions", "runs", "backlog", "plans", "commits", "procs" },
        .args = &.{ "target", "from", "sql", "args", "of", "schema" },
    },
    .{
        .name = "read",
        .kind = .builtin,
        .summary = "Read file slices, whole files, JSON/JSONL, outlines, symbols, regions, " ++
            "tails, or batch paths/qid.",
        .signature = "read{path|paths|qid, lines?, offset?, limit?, whole?, json?, jsonl?, " ++
            "tail?, match?, match_regex?, max_bytes?, region?, symbol?, symbols?, outline?, " ++
            "kinds?, body?}",
        .example = "text(read{path=\"src/main.zig\", limit=80})",
        .tags = &.{
            "file",   "cat",  "head",  "tail",  "view", "source", "symbol", "outline",
            "region", "json", "jsonl", "batch",
        },
        .args = &.{
            "path",   "paths",   "qid",     "offset", "limit",       "whole",     "lines",
            "json",   "jsonl",   "tail",    "match",  "match_regex", "max_bytes", "region",
            "symbol", "symbols", "outline", "kinds",  "body",
        },
    },
    .{
        .name = "edit",
        .kind = .builtin,
        .summary = "Edit files by line range (optional N#tag anchor), insert before/after, " ++
            "batched edits={...} (<=64/call, any order), or bulk replace-all (find/with, kinds, " ++
            "optional top-level expect?, dry=true; >8 MiB/file: huge=true).",
        .signature = "edit{path, lines={a,b}, replace=..., seen?, force?} | " ++
            "edit{path, line=N, before|after=..., seen?, force?} | " ++
            "edit{path, edits={{...}}, seen?, force?} | " ++
            "edit{path|paths|glob|qid, find, with, regex?, kinds?, expect?, dry?, huge?}",
        .example = "edit{path=\"src/a.zig\", find=\"old\", with=\"new\", kinds={\"code\"}}",
        .tags = &.{
            "replace",    "lines",   "line", "before", "after", "regex", "patch", "modify",
            "substitute", "rewrite", "sed",  "seen",   "lint",  "force", "tag",   "bulk",
        },
        .args = &.{
            "path", "lines", "line", "replace", "before", "after", "edits", "seen",  "force",
            "glob", "paths", "qid",  "find",    "with",   "steps", "regex", "kinds", "expect",
            "dry",
        },
    },
    .{
        .name = "write",
        .kind = .builtin,
        .summary = "Create, overwrite, or append to a file.",
        .signature = "write{path, content|append}",
        .example = "write{path=\"src/new.zig\", content=\"const x = 1;\\n\"}",
        .tags = &.{ "create", "save", "file", "overwrite", "append" },
        .args = &.{ "path", "content", "append" },
    },
    .{
        .name = "git",
        .kind = .builtin,
        .summary = "Run any git command with no shell (git{args={...}, dir?}), or report git " ++
            "status, staged diff, hunks, log, show and blame.",
        .signature = "git{args, dir?} | git{\"status\", \"--short\"} | " ++
            "git{base?, rev?, range?, staged?, paths?, hunks?, log?, show?, blame?}",
        .example = "text(git{staged=true, hunks=true})",
        .tags = &.{ "diff", "staged", "status", "commit", "blame", "hunks", "branch", "repo" },
        .args = &.{
            "base", "rev", "range", "staged", "paths", "names", "hunks", "log", "show", "blame",
        },
    },
    .{
        .name = "grep",
        .kind = .builtin,
        .summary = "Search literal or regex patterns across files; returns Collection ({rows, paths, qid, total, totals, text}); chain :where/:select/:agg/:take/:read/:edit.",
        .signature = "grep{pattern, path?, glob?, regex?, extract?, multiline?, kinds?, " ++
            "context?, body?, binary?, huge?}",
        .example = "local g = grep{pattern=\"fn main\", path=\"src\", glob=\"*.zig\"}; text(g:read())",
        .tags = &.{ "search", "rg", "find", "match", "regex", "text" },
        .args = &.{
            "pattern", "path",    "glob", "regex",  "extract", "multiline",
            "kinds",   "context", "body", "binary", "huge",
        },
    },
    .{
        .name = "check",
        .kind = .builtin,
        .summary = "Run fast compile and static diagnostics on edited paths.",
        .signature = "check{paths?} -> {ok, report, items, text}",
        .example = "local r = check{paths={\"src/a.zig\"}}; text(r)",
        .tags = &.{ "compile", "lint", "diagnostics", "typecheck", "verify" },
    },
    .{
        .name = "tests",
        .kind = .builtin,
        .summary = "Run project tests filtered by package or test name.",
        .signature = "tests{packages?, names?, seconds?} -> result",
        .example = "local r = tests{names={\"capability_search\"}}; text(r.text)",
        .tags = &.{ "test", "unit", "verify", "suite" },
        .args = &.{ "packages", "names", "seconds" },
    },
    .{
        .name = "img",
        .kind = .builtin,
        .summary = "View/crop images as multimodal attachments, run visual/numeric compare " ++
            "(side_by_side, diff heatmap, metrics, ROI crop, changed_regions), sample pixel hex/RGBA, " ++
            "check WCAG contrast, or extract palette (full guide: help{load=\"img\"}).",
        .signature = "img{path?, paths?, label?, labels?, max_side?=1568, attach?, " ++
            "tile?=bool|1..6, crop?={x,y,w,h,label?}, crops?, " ++
            "compare?={ref,actual,crop?,ref_crop?,actual_crop?}, " ++
            "mode?=\"both\"|\"side_by_side\"|\"diff\"|\"metrics\", threshold?=8, " ++
            "sample?={{x=N,y=N},..}, contrast?={fg,bg}|{{fg,bg,label?},..}, palette?=true|N|{x?,y?,w?,h?,top?}}",
        .example = "local r = img{compare={ref=\"ref.png\", actual=\"actual.png\"}, mode=\"both\", tile=false}; return {r = r}",
        .tags = &.{
            "image",      "png",        "jpeg",    "gif",  "webp",
            "screenshot", "crop",       "compare", "diff", "color",
            "palette",    "eyedropper", "vision",  "tile", "contrast",
            "wcag",
        },
        .args = &.{
            "path",     "paths",   "label",    "labels",
            "max_side", "attach",  "tile",     "crop",
            "crops",    "compare", "mode",     "threshold",
            "sample",   "palette", "contrast",
        },
    },
    .{
        .name = "http",
        .kind = .builtin,
        .summary = "Send vault-backed HTTP requests with redaction, auto r.json, and " ++
            "max_response_bytes (default 256 KiB, max 4 MiB).",
        .signature = "http{url, method?, headers?, query?, body?, json?, body_kind?, auth?, " ++
            "credentials?, credential_bindings?, timeout_ms?, max_response_bytes?}",
        .example = "local r = http.get{url=\"https://api.example.com/v1/items\", " ++
            "max_response_bytes=1048576}",
        .tags = &.{ "web", "api", "fetch", "curl", "rest", "egress", "vault", "network" },
        .args = &.{
            "url",         "method",              "headers",    "query",
            "body",        "json",                "body_kind",  "auth",
            "credentials", "credential_bindings", "timeout_ms", "max_response_bytes",
        },
    },
    .{
        .name = "help",
        .kind = .builtin,
        .summary = "Fuzzy capability finder and on-demand topic loader (help{load=\"http\"}).",
        .signature = "help(query?, opts?) | help{load|drop, full?} | help{topics=true}",
        .example = "text(help{load=\"http\"})",
        .tags = &.{ "discover", "docs", "search", "capabilities", "signature", "usage", "topics" },
        .args = &.{ "query", "kind", "limit", "load", "drop", "topics", "list", "full" },
    },
    .{
        .name = "expect",
        .kind = .builtin,
        .summary = "Non-fatal error mode (expect=\"any\") on tools and exact match-count " ++
            "guard (expect=N) on replace edit.",
        .signature = "tool{..., expect=\"any\", always?=true} | " ++
            "edit{glob=..., steps=..., expect=N, dry?=true}",
        .example = "local r = run{cmd=\"zig build check\", expect=\"any\"}",
        .tags = &.{ "expect", "error", "pcall", "guard", "always", "dry", "retry" },
        .args = &.{ "expect", "always", "dry" },
    },
    .{
        .name = "retry",
        .kind = .builtin,
        .summary = "Retry a flaky call up to attempts (1..10) on Lua throw or ok == false, " ++
            "with optional delay_ms (0..5000).",
        .signature = "retry{attempts, fn=function(attempt) ... end, delay_ms?=0}",
        .example = "local r = retry{attempts=3, fn=function() return tests{names={\"flaky\"}, expect=\"any\"} end}",
        .tags = &.{ "retry", "flaky", "backoff", "attempts", "delay_ms", "error", "recover" },
        .args = &.{ "attempts", "fn", "delay_ms" },
    },
    .{
        .name = "run",
        .kind = .builtin,
        .summary = "Run builds, tests, and project scripts (native fast-path for unambiguous " ++
            "reads; OS-neutral shell fallback with background jobs).",
        .signature = "run{cmd|argv|cmds|job, cwd?, env?, timeout?, background?, wait?, expect?}",
        .example = "text(run{cmd=\"zig build check\"})",
        .tags = &.{ "shell", "command", "build", "exec", "run", "script", "process", "job" },
        .args = &.{
            "cmd",  "argv",   "cmds", "cwd", "dir", "env", "timeout", "background", "job", "wait",
            "kill", "expect",
        },
    },
    .{
        .name = "agent",
        .kind = .builtin,
        .summary = "Inspect active agent status.",
        .signature = "agent.status{}",
        .example = "local r = agent.status{}; text(r)",
        .tags = &.{ "agent", "status" },
        .args = &.{ "ids", "id", "state", "match" },
    },
    .{
        .name = "workflow",
        .kind = .builtin,
        .summary = "Discover, run, manage, or author 3-tier .zon/.lua workflows " ++
            "(help{load=\"workflow\"} | skill{load=\"workflow-authoring\"}).",
        .signature = "workflow.catalog{match?, tag?, tier?} | " ++
            "workflow.start|run{name|path|code, args?} | " ++
            "workflow.wait{ids} | workflow.status{} | workflow.cancel{id} | " ++
            "workflow.handoff{id} | workflow.list{} | workflow.cleanup{}",
        .example = "local c = workflow.catalog{}; local w = workflow.start{name=\"lane\", " ++
            "args={task=\"fix foo\"}}; return {catalog=c, run=w}",
        .tags = &.{
            "workflow", "zon",  "delegate", "subagent", "lane",   "review",
            "fanout",   "loop", "factory",  "durable",  "resume", "patch",
            "author",   "port", "catalog",  "parallel", "remote", "callbacks",
        },
        .args = &.{
            "name", "path", "code", "args", "inline", "match", "tag", "tier",
            "ids",  "id",   "ref",  "run",
        },
    },
    .{
        .name = "done",
        .kind = .builtin,
        .summary = "End work with a typed completion report and verification checks.",
        .signature = "done{status=\"pass\"|\"issues\"|\"blocked\", summary, checks?, " ++
            "verdict?, blockers?, notes?, criteria?, rework?}",
        .example = "done{status=\"pass\", summary=\"verified\", checks=\"from_run\"}",
        .tags = &.{ "done", "finish", "complete", "report", "status" },
        .args = &.{
            "status",    "summary", "checks",   "issues", "not_checked",
            "red_green", "verdict", "blockers", "notes",  "criteria",
            "rework",
        },
    },
    .{
        .name = "msg",
        .kind = .builtin,
        .summary = "Send a message to your parent or a child run (resumes an ended child).",
        .signature = "msg{to?, text, call?, reply?, urgent?}",
        .example = "msg{text=\"ready for review\"}",
        .tags = &.{ "mail", "message", "notify", "resume", "coordination" },
        .args = &.{ "to", "text", "call", "reply", "urgent" },
    },
    .{
        .name = "wait",
        .kind = .builtin,
        .summary = "Wait for incoming mail or listed subagent runs.",
        .signature = "wait{mail=true, seconds?, call?} | workflow.wait{ids, seconds?}",
        .example = "text(wait{mail=true, seconds=30})",
        .tags = &.{ "wait", "mail", "sleep", "block", "coordination" },
        .args = &.{ "ids", "mail", "seconds", "call" },
    },
    .{
        .name = "wait_for",
        .kind = .builtin,
        .summary = "Watch a log file, background job, command, or PID until a marker appears.",
        .signature = "wait_for{path?|job?|command?|pid?, match?, regex?, seconds?}",
        .example = "text(wait_for{path=\"run.log\", match=\"EXIT\", seconds=120})",
        .tags = &.{ "log", "watch", "poll", "job", "process", "tail" },
        .args = &.{ "path", "job", "command", "pid", "match", "regex", "seconds", "fail" },
    },
    .{
        .name = "procs",
        .kind = .builtin,
        .summary = "List running processes started by this agent matching a pattern.",
        .signature = "procs{match?, regex?}",
        .example = "text(procs{match=\"zig\"})",
        .tags = &.{ "process", "ps", "running", "pid", "job" },
        .args = &.{ "match", "regex" },
    },
    .{
        .name = "transcript",
        .kind = .builtin,
        .summary = "Read conversation messages from a session or subagent run transcript.",
        .signature = "transcript{id?, last?, grep?, role?, tool?, from?, limit?, project?:string}",
        .example = "text(transcript{id=\"session\", last=20})",
        .tags = &.{ "transcript", "history", "messages", "conversation", "session" },
        .args = &.{ "id", "role", "tool", "grep", "from", "last", "limit", "project" },
    },
    .{
        .name = "steps",
        .kind = .builtin,
        .summary = "Run project check/fmt/test lane steps or ordered shell commands.",
        .signature = "steps{filters?, base?, check?, fmt?, tests?} | steps{{name, command}}",
        .example = "local r = steps{filters={\"codemode\"}}; text(r.text)",
        .tags = &.{ "steps", "verify", "pipeline", "checks", "tests", "fmt" },
        .args = &.{ "filters", "base", "check", "fmt", "tests", "names", "packages", "job" },
    },
    .{
        .name = "gate",
        .kind = .builtin,
        .summary = "Run the project checks.json gate sequence as a background job.",
        .signature = "gate{seconds?, wait?, job?}",
        .example = "local g = gate{wait=60}; text(g.text)",
        .tags = &.{ "gate", "verify", "ci", "checks", "release" },
        .args = &.{ "seconds", "wait", "job" },
    },
    .{
        .name = "headless",
        .kind = .builtin,
        .summary = "Run headless UI/integration scripts configured in checks.json.",
        .signature = "headless{scripts?, seconds?}",
        .example = "local r = headless{}; text(r.text)",
        .tags = &.{ "headless", "ui", "gui", "tui", "screenshot", "test" },
        .args = &.{ "scripts", "seconds" },
    },
    .{
        .name = "claim",
        .kind = .builtin,
        .summary = "Reserve file paths before editing to prevent concurrent lane conflicts.",
        .signature = "claim{paths, priority?}",
        .example = "claim{paths={\"src/a.zig\"}}",
        .tags = &.{ "lock", "reserve", "claim", "edit", "coordination" },
        .args = &.{ "paths", "priority" },
    },
    .{
        .name = "decision",
        .kind = .builtin,
        .summary = "Record or resolve an engineering decision with evidence.",
        .signature = "decision{what, why, evidence, result?, step?, plan?} | decision{id, result}",
        .example = "local id, out = decision{what=\"use enum\", why=\"strict\", evidence=\"src/a.zig:10\"}",
        .tags = &.{ "decision", "adr", "record", "rationale", "plan" },
        .args = &.{ "what", "why", "evidence", "result", "step", "plan", "id" },
    },
    .{
        .name = "request",
        .kind = .builtin,
        .summary = "Create or update a project backlog request row.",
        .signature = "request{text?:string, kind?:string, id?:integer, state?:string, " ++
            "run?:string, rank?:integer, done?:string, blocked?:string, decision?:string}",
        .example = "request{id=1, state=\"done\", decision=\"d_1\"}",
        .tags = &.{ "request", "backlog", "queue", "decision", "plan" },
        .args = &.{ "text", "kind", "id", "state", "run", "rank", "done", "blocked", "decision" },
    },
    .{
        .name = "ask_user",
        .kind = .builtin,
        .summary = "Ask the user structured questions when blocked on scope or ambiguity.",
        .signature = "ask_user{questions={{question, options?|kind?}}}",
        .example = "text(ask_user{questions={{question=\"Proceed?\", options={\"Yes\", \"No\"}}}})",
        .tags = &.{ "ask", "question", "user", "clarify", "escalate" },
        .args = &.{"questions"},
    },
    .{
        .name = "changes",
        .kind = .builtin,
        .summary = "Read recent commits, ended child runs, mail, and checks in the session tree.",
        .signature = "changes{since?, limit?}",
        .example = "text(changes{limit=20})",
        .tags = &.{ "changes", "activity", "events", "commits", "mail" },
        .args = &.{ "since", "limit" },
    },
    .{
        .name = "search",
        .kind = .builtin,
        .summary = "Search project memory, plans, decisions, and lessons.",
        .signature = "search{query, [\"in\"]?|scope?, limit?}",
        .example = "text(search{query=\"codemode\"})",
        .tags = &.{ "search", "memory", "lessons", "decisions", "plans" },
        .args = &.{ "query", "q", "text", "in", "limit", "k", "n" },
    },
    .{
        .name = "lessons",
        .kind = .builtin,
        .summary = "Query recorded project lessons by topic, file, symbol, or keyword.",
        .signature = "lessons{about?, file?, symbol?, topic?, limit?}",
        .example = "text(lessons{topic=\"codemode\", limit=5})",
        .tags = &.{ "lessons", "knowledge", "postmortem", "pitfalls" },
        .args = &.{ "about", "query", "file", "symbol", "topic", "limit", "id" },
    },
    .{
        .name = "lesson",
        .kind = .builtin,
        .summary = "Record a new lesson with symptom, cause, and fix.",
        .signature = "lesson{topic, title?, symptom, cause, fix, cites?}",
        .example = "lesson{topic=\"zig\", symptom=\"drift\", cause=\"dup\", fix=\"unify\"}",
        .tags = &.{ "lesson", "record", "knowledge", "postmortem" },
        .args = &.{ "id", "topic", "title", "symptom", "cause", "fix", "cites" },
    },
    .{
        .name = "skill",
        .kind = .builtin,
        .summary = "Load, drop, select, or deselect one named skill.",
        .signature = "skill{load|drop|select|deselect=\"name\"}",
        .example = "skill{load=\"zig-lang\"}",
        .tags = &.{ "skill", "instructions", "guide", "load", "drop" },
        .args = &.{ "load", "drop", "select", "deselect" },
    },
    .{
        .name = "continue",
        .kind = .builtin,
        .summary = "Resume a paused wait script with locals intact (sole statement in script).",
        .signature = "continue{run=\"rN\"}",
        .example = "continue{run=\"r1\"}",
        .tags = &.{ "continue", "resume", "wait", "paused", "script" },
        .args = &.{"run"},
    },
    .{
        .name = "resume",
        .kind = .builtin,
        .summary = "Patch a failed kept script by line position or code and resume it.",
        .signature = "resume{run, edit?, lines?|line?, replace?|before?|after?} | resume{run, code}",
        .example = "resume{run=\"r1\", edit=1, lines={10, 12}, replace=\"new line\"}",
        .tags = &.{ "resume", "patch", "retry", "kept", "script" },
        .args = &.{ "run", "edit", "lines", "line", "last", "replace", "before", "after", "code" },
    },
    .{
        .name = "disk",
        .kind = .builtin,
        .summary = "Check free disk space and .zig-cache size under the project root.",
        .signature = "disk{dir?, floor?}",
        .example = "local d = disk{}; text(d.text)",
        .tags = &.{ "disk", "space", "storage", "cache", "gib" },
        .args = &.{ "dir", "floor" },
    },
    .{
        .name = "disk_free",
        .kind = .builtin,
        .summary = "Read free and total bytes on a volume via statvfs.",
        .signature = "disk_free{path?}",
        .example = "local d = disk_free{}; text(d.text)",
        .tags = &.{ "disk", "free", "space", "statvfs", "volume" },
        .args = &.{"path"},
    },
    .{
        .name = "stat",
        .kind = .builtin,
        .summary = "Inspect file existence, kind, size, and mtime without following symlinks.",
        .signature = "stat{path}",
        .example = "local s = stat{path=\"src/main.zig\"}; text(s.text)",
        .tags = &.{ "stat", "lstat", "exists", "size", "mtime", "file" },
        .args = &.{"path"},
    },
    .{
        .name = "chmod",
        .kind = .builtin,
        .summary = "Change file or directory permissions " ++
            "(octal or symbolic like +x) via Zig stdlib.",
        .signature = "chmod{\"+x\", \"script.sh\"} | " ++
            "chmod{args={\"-R\", \"0755\", \"dir\"}, dir?, dry?, expect?}",
        .example = "local r = chmod{\"+x\", \"scripts/run.sh\"}; text(r.text)",
        .tags = &.{ "chmod", "permissions", "mode", "executable", "octal", "fs", "filesystem" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "ln",
        .kind = .builtin,
        .summary = "Create symbolic (-s) or hard links via Zig stdlib under policy and sandbox.",
        .signature = "ln{\"-s\", \"target\", \"link\"} | " ++
            "ln{args={\"-sf\", \"target\", \"link\"}, dir?, dry?, expect?}",
        .example = "local r = ln{\"-s\", \"src/a.zig\", \"link.zig\"}; text(r.text)",
        .tags = &.{ "ln", "symlink", "link", "hardlink", "fs", "filesystem" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "touch",
        .kind = .builtin,
        .summary = "Create empty files or update timestamps without truncating content.",
        .signature = "touch{\"a\", \"b\"} | touch{args={\"-c\", \"path...\"}, dir?, dry?, expect?}",
        .example = "local r = touch{\"tmp/stamp\"}; text(r.text)",
        .tags = &.{ "touch", "mtime", "timestamp", "create", "empty", "fs", "filesystem" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "du",
        .kind = .builtin,
        .summary = "Compute streaming disk usage per directory (-s, -d N, -h, -a) via Zig stdlib.",
        .signature = "du{\"-s\", \".zig-cache\", \"zig-out\"} | du{\"-d\", \"1\", \".\"}",
        .example = "local r = du{\"-d\", \"1\", \".\"}; text(r.text)",
        .tags = &.{ "du", "disk", "usage", "size", "bytes", "space", "fs", "filesystem" },
        .args = &.{ "args", "dir", "expect" },
    },
    .{
        .name = "sha256",
        .kind = .builtin,
        .summary = "Compute or verify (-c) streaming SHA-256 digests of files or strings.",
        .signature = "sha256{\"file1\", \"file2\"} | " ++
            "sha256{\"-c\", \"sums.txt\"} | sha256{text=\"...\"}",
        .example = "local r = sha256{\"zig-out/bin/ymir\"}; text(r.text)",
        .tags = &.{ "sha256", "hash", "checksum", "digest", "shasum", "sha256sum", "verify" },
        .args = &.{ "args", "dir", "text", "expect" },
    },
    .{
        .name = "which",
        .kind = .builtin,
        .summary = "Find executables on PATH cross-platform without spawning a shell.",
        .signature = "which{\"zig\", \"rg\", \"git\"} | which{\"-a\", \"zig\"}",
        .example = "local w = which{\"zig\", \"git\"}; text(w.text)",
        .tags = &.{ "which", "where", "command", "path", "binary", "executable", "tool" },
        .args = &.{ "args", "expect" },
    },
    .{
        .name = "diff",
        .kind = .builtin,
        .summary = "Compute unified diff (-u) or brief status (-q) between any two readable files.",
        .signature = "diff{\"-u\", \"a.txt\", \"b.txt\"} | diff{\"-q\", \"a\", \"b\"}",
        .example = "local d = diff{\"-u\", \"old.txt\", \"new.txt\"}; text(d.patch)",
        .tags = &.{ "diff", "compare", "patch", "unified", "files", "fs" },
        .args = &.{ "args", "dir", "expect" },
    },
    .{
        .name = "tar",
        .kind = .builtin,
        .summary = "List (-t), extract (-x), or create (-c) " ++
            ".tar/.tar.gz archives with zip-slip protection.",
        .signature = "tar{\"-tzf\", \"a.tar.gz\"} | " ++
            "tar{\"-xf\", \"a.tar.gz\", \"-C\", \"out\"} | " ++
            "tar{\"-cf\", \"out.tar\", \"src\"}",
        .example = "local r = tar{\"-tzf\", \"release.tar.gz\"}; text(r.text)",
        .tags = &.{ "tar", "tgz", "gzip", "archive", "extract", "untar", "fs" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "unzip",
        .kind = .builtin,
        .summary = "List (-l) or extract (-d/-o/-n) .zip archives " ++
            "with zip-slip and zip-bomb protection.",
        .signature = "unzip{\"-l\", \"a.zip\"} | unzip{\"a.zip\", \"-d\", \"out\"}",
        .example = "local r = unzip{\"-l\", \"bundle.zip\"}; text(r.text)",
        .tags = &.{ "unzip", "zip", "archive", "extract", "fs" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "mv",
        .kind = .builtin,
        .summary = "Move or rename files and directories via Zig stdlib under policy and sandbox.",
        .signature = "mv{\"src\", \"dst\"} | mv{args={...}, dir?, dry?, expect?}",
        .example = "local r = mv{\"src/old.zig\", \"src/new.zig\"}; text(r.text)",
        .tags = &.{ "mv", "move", "rename", "file", "dir", "folder", "fs", "filesystem" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "cp",
        .kind = .builtin,
        .summary = "Copy files or directory trees (-r/-a) via Zig stdlib under policy and sandbox.",
        .signature = "cp{\"-r\", \"src\", \"dst\"} | cp{args={...}, dir?, dry?, expect?}",
        .example = "local r = cp{\"-r\", \"src/a\", \"src/b\"}; text(r.text)",
        .tags = &.{ "cp", "copy", "duplicate", "file", "dir", "folder", "fs", "recursive" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "mkdir",
        .kind = .builtin,
        .summary = "Create directories (-p for parents) via Zig stdlib under policy and sandbox.",
        .signature = "mkdir{\"-p\", \"a/b\"} | mkdir{args={...}, dir?, dry?, expect?}",
        .example = "local r = mkdir{\"-p\", \"tmp/out\"}; text(r.text)",
        .tags = &.{ "mkdir", "directory", "folder", "create", "parents", "fs", "filesystem" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "rm",
        .kind = .builtin,
        .summary = "Remove files or directories (-r/-f/-d) via Zig stdlib under policy and sandbox.",
        .signature = "rm{\"-rf\", \"path\"} | rm{args={...}, dir?, dry?, expect?}",
        .example = "local r = rm{\"-rf\", \"tmp/out\"}; text(r.text)",
        .tags = &.{ "rm", "remove", "delete", "unlink", "rmdir", "cleanup", "fs", "file", "dir" },
        .args = &.{ "args", "dir", "dry", "expect" },
    },
    .{
        .name = "remove",
        .kind = .builtin,
        .summary = "Remove fixed build cache folders (.zig-cache, zig-out, zig-pkg).",
        .signature = "remove{caches?, dir?}",
        .example = "local r = remove{caches={\".zig-cache\", \"zig-out\"}}; text(r.text)",
        .tags = &.{ "remove", "clean", "cache", "zig-cache", "disk" },
        .args = &.{ "caches", "dir" },
    },
    .{
        .name = "pick",
        .kind = .builtin,
        .summary = "Project selected fields from a structured result or list of records.",
        .signature = "pick(r, fields, max?)",
        .example = "text(pick(r, {\"path\", \"line\"}))",
        .tags = &.{ "pick", "project", "fields", "filter", "table" },
        .args = &.{ "r", "fields", "max" },
    },
    .{
        .name = "filter",
        .kind = .builtin,
        .summary = "Data helpers (Drizzle/Kysely-style lazy ORM with pushdown & shared scan on files{}/symbols{}/grep{}/db{}): " ++
            "where, where_any, having, filter, reject, select, rename, extend, pluck, map, flat_map, each, reduce, partition, or_else, count, count_by, top, uniq, distinct, group_by, " ++
            "sort_by, order_by, take, limit, drop, offset, slice, sum, stats, first, last, min_by, max_by, any, every, none, reverse, compact, " ++
            "chunk, zip, pipe, join_by, inner_join, left_join, semi_join, intersect, anti_join, except, index_by, agg, top_per, window, extract, union, concat, union_all, parse_files, sections, keys, values, entries, enumerate, split, join.",
        .signature = "where/where_any/having/filter/reject | select/rename/extend/pluck | map/flat_map | sort_by/order_by | take/limit/drop/offset | first/last | min_by/max_by | " ++
            "any/every/none | agg(group?, spec, order?) | top_per/window | extract | top/count_by | join_by/inner_join/left_join/semi_join/intersect/anti_join/except(rhs, {on=,prefix?,select?,drop_rk?}|lk?, rk?) | " ++
            "parse_files/sections | reverse | compact | chunk(n) | zip(rhs) | pipe(fn, ...) | partition | or_else | reduce | each | uniq/distinct | group_by | index_by | sum | stats | union | concat/union_all | keys | values | entries | enumerate | split | join",
        .example = "return files{path=\"src\", glob=\"!*_test.zig\"}" ++
            ":where{ext=\"zig\"}:agg(\"dir\", {n=\"count\", bytes=\"sum(bytes)\"}, \"-bytes\")",
        .tags = &.{
            "where", "where_any", "having",     "filter",    "reject",    "rename",    "extend",    "pluck",     "map",     "flat_map", "partition",   "or_else",
            "count", "count_by",  "uniq",       "distinct",  "group_by",  "sort_by",   "order_by",  "take",      "limit",   "drop",     "offset",      "sum",
            "stats", "first",     "last",       "min_by",    "max_by",    "any",       "every",     "none",      "reverse", "compact",  "chunk",       "zip",
            "pipe",  "join_by",   "inner_join", "left_join", "semi_join", "intersect", "anti_join", "except",    "agg",     "top_per",  "window",      "extract",
            "union", "concat",    "union_all",  "index_by",  "keys",      "values",    "entries",   "enumerate", "split",   "join",     "parse_files", "sections",
            "range", "iterate",   "take_while", "scan",      "data",      "rows",      "shape",     "dedup",     "sort",    "group",    "rank",        "top",
            "lazy",  "pipeline",  "toon",       "table",     "either",    "errors",    "recover",   "fallback",
        },
    },
    .{
        .name = "stacks",
        .kind = .builtin,
        .summary = "Capture thread stack frames of a running process started by this agent.",
        .signature = "stacks{pid}",
        .example = "text(stacks{pid=12345})",
        .tags = &.{ "stacks", "sample", "hang", "deadlock", "pid", "debug" },
        .args = &.{"pid"},
    },
    .{
        .name = "glossary",
        .kind = .builtin,
        .summary = "Ymir core terms: script (Lua turn), qid (virtual result handle), " ++
            "lane (subagent worktree), check{} (fast compile/lint) vs run{} (shell exec), " ++
            "help() (fuzzy finder), continue{run=\"rN\"} (resume kept wait), claim{} (file lock).",
        .signature = "help(\"glossary\")",
        .example = "text(help(\"glossary\")) -- script, qid, lane, check{}, run{}, help(), " ++
            "continue{run=\"r1\"}, claim{}",
        .tags = &.{
            "terms", "concepts", "definitions", "script",   "qid",   "lane",
            "check", "run",      "help",        "continue", "claim",
        },
    },
    .{
        .name = "rules",
        .kind = .builtin,
        .summary = "Ymir routing & guardrails: When reading/searching/moving files -> " ++
            "use read{}/grep{}/files{}/symbols{}/db{}/mv{}/cp{}/mkdir{}/rm{} (not run{}); " ++
            "read before edit & keep minimal diff; " ++
            "verify with check{} then tests{} before done{}; " ++
            "privacy/safety -> no secrets, real handles, or home paths.",
        .signature = "help(\"rules\")",
        .example = "text(help(\"rules\")) -- When X -> use Y: read->read{}, search->grep{}, " ++
            "file ops->mv{}/cp{}/mkdir{}/rm{}, git->git{}, verify->check{}",
        .tags = &.{
            "guardrails", "routing", "policy", "workflow",    "safety",
            "privacy",    "minimal", "verify", "conventions",
        },
        .args = &.{},
    },
};

const TokenList = struct {
    buf: [MAX_QUERY_BYTES]u8 = undefined,
    starts: [MAX_QUERY_TOKENS]u16 = undefined,
    lens: [MAX_QUERY_TOKENS]u16 = undefined,
    count: usize = 0,

    fn slice(self: *const TokenList, idx: usize) []const u8 {
        const start = self.starts[idx];
        const len = self.lens[idx];
        return self.buf[start .. start + len];
    }
};

fn is_token_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn tokenize_query(raw: []const u8) TokenList {
    var list: TokenList = .{};
    var out_pos: usize = 0;
    var i: usize = 0;
    while (i < raw.len and list.count < MAX_QUERY_TOKENS) {
        while (i < raw.len and !is_token_char(raw[i])) : (i += 1) {}
        if (i >= raw.len) break;
        const tok_start = out_pos;
        while (i < raw.len and is_token_char(raw[i])) : (i += 1) {
            if (out_pos >= list.buf.len) break;
            list.buf[out_pos] = std.ascii.toLower(raw[i]);
            out_pos += 1;
        }
        const tok_len = out_pos - tok_start;
        if (tok_len > 0) {
            list.starts[list.count] = @intCast(tok_start);
            list.lens[list.count] = @intCast(tok_len);
            list.count += 1;
        }
    }
    return list;
}

fn normalize_lower(dst: []u8, src: []const u8) []const u8 {
    const n = @min(dst.len, src.len);
    for (0..n) |i| {
        dst[i] = std.ascii.toLower(src[i]);
    }
    return dst[0..n];
}

fn contains_lower(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0 or needle_lower.len > haystack.len) return false;
    const end = haystack.len - needle_lower.len + 1;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        var matched = true;
        for (0..needle_lower.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != needle_lower[j]) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

fn starts_with_lower(text: []const u8, prefix_lower: []const u8) bool {
    if (prefix_lower.len == 0 or prefix_lower.len > text.len) return false;
    for (0..prefix_lower.len) |i| {
        if (std.ascii.toLower(text[i]) != prefix_lower[i]) return false;
    }
    return true;
}

fn eql_lower(a: []const u8, b_lower: []const u8) bool {
    if (a.len != b_lower.len) return false;
    for (0..a.len) |i| {
        if (std.ascii.toLower(a[i]) != b_lower[i]) return false;
    }
    return true;
}

/// Computes bounded Levenshtein distance between `a` (arbitrary case) and `b_lower` (lowercase).
/// Returns `max_dist + 1` when either string exceeds `MAX_EDIT_TOKEN_BYTES` or length delta
/// exceeds `max_dist`.
fn bounded_edit_distance(a: []const u8, b_lower: []const u8, max_dist: u8) u8 {
    if (a.len > MAX_EDIT_TOKEN_BYTES or b_lower.len > MAX_EDIT_TOKEN_BYTES) return max_dist + 1;
    const diff = if (a.len > b_lower.len) a.len - b_lower.len else b_lower.len - a.len;
    if (diff > max_dist) return max_dist + 1;
    if (a.len == 0) return @intCast(b_lower.len);
    if (b_lower.len == 0) return @intCast(a.len);

    var prev: [MAX_EDIT_TOKEN_BYTES + 1]u8 = undefined;
    var curr: [MAX_EDIT_TOKEN_BYTES + 1]u8 = undefined;
    for (0..b_lower.len + 1) |j| prev[j] = @intCast(j);

    for (0..a.len) |i| {
        const ca = std.ascii.toLower(a[i]);
        curr[0] = @intCast(i + 1);
        var row_min: u8 = curr[0];
        for (0..b_lower.len) |j| {
            const cost: u8 = if (ca == b_lower[j]) 0 else 1;
            const del = prev[j + 1] +| 1;
            const ins = curr[j] +| 1;
            const sub = prev[j] +| cost;
            const cell = @min(del, @min(ins, sub));
            curr[j + 1] = cell;
            if (cell < row_min) row_min = cell;
        }
        if (row_min > max_dist) return max_dist + 1;
        @memcpy(prev[0 .. b_lower.len + 1], curr[0 .. b_lower.len + 1]);
    }
    return prev[b_lower.len];
}

/// Scores a fuzzy subsequence match of `needle_lower` inside `haystack` (0 if not a subsequence).
fn subsequence_score(haystack: []const u8, needle_lower: []const u8) u32 {
    if (needle_lower.len < 2 or haystack.len < needle_lower.len) return 0;
    var ni: usize = 0;
    var first_pos: usize = 0;
    var last_pos: usize = 0;
    for (haystack, 0..) |hc, hi| {
        if (std.ascii.toLower(hc) == needle_lower[ni]) {
            if (ni == 0) first_pos = hi;
            last_pos = hi;
            ni += 1;
            if (ni == needle_lower.len) break;
        }
    }
    if (ni < needle_lower.len) return 0;
    const span = (last_pos - first_pos) + 1;
    if (span > needle_lower.len * 3) return 0;
    const compactness: u32 = @intCast((needle_lower.len * 45) / span);
    return @max(compactness, 15);
}

fn score_word_in_text(text: []const u8, token: []const u8, exact_pts: u32, prefix_pts: u32) u32 {
    var best: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !is_token_char(text[i])) : (i += 1) {}
        const start = i;
        while (i < text.len and is_token_char(text[i])) : (i += 1) {}
        if (i == start) break;
        const word = text[start..i];
        if (eql_lower(word, token)) {
            return exact_pts;
        } else if (starts_with_lower(word, token)) {
            if (prefix_pts > best) best = prefix_pts;
        }
    }
    return best;
}

fn score_token_against_name(name: []const u8, token: []const u8) u32 {
    if (eql_lower(name, token)) return 260;
    if (starts_with_lower(name, token)) return 170;

    var best: u32 = 0;
    // Split dotted/underscored/dashed segments (e.g. "github.create_pr" -> "github", "pr").
    var i: usize = 0;
    while (i < name.len) {
        while (i < name.len and !std.ascii.isAlphanumeric(name[i])) : (i += 1) {}
        const start = i;
        while (i < name.len and std.ascii.isAlphanumeric(name[i])) : (i += 1) {}
        if (i == start) break;
        const seg = name[start..i];
        if (eql_lower(seg, token)) {
            best = @max(best, 220);
        } else if (starts_with_lower(seg, token)) {
            best = @max(best, 145);
        } else if (token.len >= 4) {
            const max_d: u8 = if (token.len >= 6) 2 else 1;
            const d = bounded_edit_distance(seg, token, max_d);
            if (d == 1) best = @max(best, 75) else if (d == 2) best = @max(best, 45);
        }
    }
    if (best > 0) return best;

    if (token.len >= 2 and contains_lower(name, token)) return 95;
    if (token.len >= 4) {
        const max_d: u8 = if (token.len >= 6) 2 else 1;
        const d = bounded_edit_distance(name, token, max_d);
        if (d == 1) return 80;
        if (d == 2) return 45;
    }
    return subsequence_score(name, token);
}

fn score_token_against_tags(tags: []const []const u8, token: []const u8) u32 {
    var best: u32 = 0;
    for (tags) |tag| {
        if (eql_lower(tag, token)) return 190;
        const seg_score = score_word_in_text(tag, token, 180, 120);
        if (seg_score > best) best = seg_score;
        if (best < 120 and starts_with_lower(tag, token)) {
            best = @max(best, 120);
        }
        if (best < 75 and token.len >= 4) {
            const max_d: u8 = if (token.len >= 6) 2 else 1;
            const d = bounded_edit_distance(tag, token, max_d);
            if (d == 1) best = @max(best, 70) else if (d == 2) best = @max(best, 45);
        }
    }
    return best;
}

fn score_token_against_args(args: []const []const u8, token: []const u8) u32 {
    var best: u32 = 0;
    for (args) |arg| {
        if (eql_lower(arg, token)) return 135;
        if (starts_with_lower(arg, token)) {
            best = @max(best, 85);
        }
    }
    return best;
}

fn score_entry(entry: CapabilityEntry, trimmed_lower: []const u8, tokens: *const TokenList) u32 {
    var total: u32 = 0;

    // Whole-query bonuses against name and tags.
    if (eql_lower(entry.name, trimmed_lower)) {
        total += 1000;
    } else if (starts_with_lower(entry.name, trimmed_lower)) {
        total += 480;
    } else if (trimmed_lower.len >= 3 and contains_lower(entry.name, trimmed_lower)) {
        total += 260;
    }
    for (entry.tags) |tag| {
        if (eql_lower(tag, trimmed_lower)) {
            total += 360;
            break;
        }
    }

    var matched_tokens: usize = 0;
    for (0..tokens.count) |ti| {
        const tok = tokens.slice(ti);
        var tok_best: u32 = 0;
        tok_best = @max(tok_best, score_token_against_name(entry.name, tok));
        tok_best = @max(tok_best, score_token_against_tags(entry.tags, tok));
        tok_best = @max(tok_best, score_token_against_args(entry.args, tok));

        const sum_word = score_word_in_text(entry.summary, tok, 100, 65);
        tok_best = @max(tok_best, sum_word);
        if (tok_best < 35 and tok.len >= 3 and contains_lower(entry.summary, tok)) {
            tok_best = 35;
        }
        const sig_word = score_word_in_text(entry.signature, tok, 70, 45);
        tok_best = @max(tok_best, sig_word);

        if (tok_best >= MIN_MATCH_SCORE) {
            matched_tokens += 1;
            total += tok_best;
        }
    }

    if (tokens.count > 1 and matched_tokens == tokens.count) {
        total += 260;
    } else if (tokens.count > 1 and matched_tokens > 0) {
        total += @intCast((matched_tokens * 80) / tokens.count);
    }

    return total;
}

fn score_suggestion(
    entry: CapabilityEntry,
    trimmed_lower: []const u8,
    tokens: *const TokenList,
) u32 {
    var best: u32 = 0;
    const whole_d = bounded_edit_distance(entry.name, trimmed_lower, 3);
    if (whole_d <= 3) {
        best = @max(best, 40 - @as(u32, whole_d) * 10);
    }
    best = @max(best, subsequence_score(entry.name, trimmed_lower));
    for (0..tokens.count) |ti| {
        const tok = tokens.slice(ti);
        const d = bounded_edit_distance(entry.name, tok, 2);
        if (d <= 2) best = @max(best, 30 - @as(u32, d) * 10);
        for (entry.tags) |tag| {
            const td = bounded_edit_distance(tag, tok, 2);
            if (td <= 2) best = @max(best, 26 - @as(u32, td) * 8);
        }
        // Shared first letter + similar length gives a gentle fallback when catalog is small.
        if (tok.len > 0 and entry.name.len > 0 and
            std.ascii.toLower(entry.name[0]) == tok[0])
        {
            best = @max(best, 5);
        }
    }
    return best;
}

fn kind_rank(kind: CapabilityKind) u8 {
    return switch (kind) {
        .builtin => 0,
        .plugin => 2,
        .mcp => 3,
    };
}

fn match_less_than(catalog: []const CapabilityEntry, a: ScoredMatch, b: ScoredMatch) bool {
    if (a.score != b.score) return a.score > b.score;
    const ea = catalog[a.index];
    const eb = catalog[b.index];
    const ka = kind_rank(ea.kind);
    const kb = kind_rank(eb.kind);
    if (ka != kb) return ka < kb;
    if (ea.name.len != eb.name.len) return ea.name.len < eb.name.len;
    return std.mem.order(u8, ea.name, eb.name) == .lt;
}

fn sort_matches(catalog: []const CapabilityEntry, items: []ScoredMatch) void {
    // Insertion sort is deterministic and fast for bounded catalogs (<= MAX_CATALOG_ENTRIES).
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0 and match_less_than(catalog, cur, items[j - 1])) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = cur;
    }
}

/// Ranks matching capabilities from `catalog` for `raw_query`.
/// Empty queries return zero matches so formatters emit the concise category index.
pub fn search_capabilities(
    gpa: Allocator,
    catalog: []const CapabilityEntry,
    raw_query: []const u8,
    options: SearchOptions,
) SearchError!SearchResult {
    if (raw_query.len > MAX_QUERY_BYTES) return error.QueryTooLong;
    if (catalog.len > MAX_CATALOG_ENTRIES) return error.TooManyCapabilities;

    const trimmed = std.mem.trim(u8, raw_query, " \t\r\n");
    const tokens = tokenize_query(trimmed);

    var considered: usize = 0;
    for (catalog) |entry| {
        if (options.kind) |want_kind| {
            if (entry.kind != want_kind) continue;
        }
        considered += 1;
    }

    if (trimmed.len == 0 or tokens.count == 0) {
        return .{
            .matches = &.{},
            .suggestions = &.{},
            .total_considered = considered,
            .truncated = false,
        };
    }

    var lower_buf: [MAX_QUERY_BYTES]u8 = undefined;
    const trimmed_lower = normalize_lower(&lower_buf, trimmed);

    var scored: std.ArrayList(ScoredMatch) = .empty;
    defer scored.deinit(gpa);

    for (catalog, 0..) |entry, idx| {
        if (options.kind) |want_kind| {
            if (entry.kind != want_kind) continue;
        }
        const s = score_entry(entry, trimmed_lower, &tokens);
        if (s >= MIN_MATCH_SCORE) {
            try scored.append(gpa, .{ .index = idx, .score = s });
        }
    }

    const top_k = @min(@max(options.limit, 1), MAX_TOP_K);
    if (scored.items.len > 0) {
        sort_matches(catalog, scored.items);
        const keep = @min(scored.items.len, top_k);
        const out_matches = try gpa.dupe(ScoredMatch, scored.items[0..keep]);
        return .{
            .matches = out_matches,
            .suggestions = &.{},
            .total_considered = considered,
            .truncated = scored.items.len > keep,
        };
    }

    // Zero direct matches: compute closest fallback suggestions.
    var sug: std.ArrayList(ScoredMatch) = .empty;
    defer sug.deinit(gpa);
    for (catalog, 0..) |entry, idx| {
        if (options.kind) |want_kind| {
            if (entry.kind != want_kind) continue;
        }
        const s = score_suggestion(entry, trimmed_lower, &tokens);
        if (s > 0) {
            try sug.append(gpa, .{ .index = idx, .score = s });
        }
    }
    if (sug.items.len == 0) {
        // Still suggest top entries from the filtered catalog so fallback is always helpful.
        for (catalog, 0..) |entry, idx| {
            if (options.kind) |want_kind| {
                if (entry.kind != want_kind) continue;
            }
            try sug.append(gpa, .{ .index = idx, .score = 1 });
            if (sug.items.len >= MAX_SUGGESTIONS) break;
        }
    }
    sort_matches(catalog, sug.items);
    const keep_sug = @min(sug.items.len, MAX_SUGGESTIONS);
    const out_sug: []ScoredMatch = if (keep_sug > 0)
        try gpa.dupe(ScoredMatch, sug.items[0..keep_sug])
    else
        &.{};

    return .{
        .matches = &.{},
        .suggestions = out_sug,
        .total_considered = considered,
        .truncated = false,
    };
}

/// Strips standalone `tools.` prefixes from Lua snippets so canonical output never emits them.
pub fn canonicalize_snippet(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const prefix = "tools.";
    var i: usize = 0;
    while (i < raw.len) {
        if (i + prefix.len <= raw.len and
            std.mem.eql(u8, raw[i .. i + prefix.len], prefix) and
            (i == 0 or !is_token_char(raw[i - 1])))
        {
            i += prefix.len;
            continue;
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }
    return try out.toOwnedSlice(gpa);
}

fn append_clipped(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    max_len: usize,
) Allocator.Error!void {
    if (text.len <= max_len) {
        try out.appendSlice(gpa, text);
        return;
    }
    if (max_len <= 3) {
        try out.appendSlice(gpa, "..."[0..max_len]);
        return;
    }
    try out.appendSlice(gpa, text[0 .. max_len - 3]);
    try out.appendSlice(gpa, "...");
}

/// Formats one capability entry into compact text guaranteed `<= MAX_ENTRY_CHARS` (500 bytes),
/// with a copy-paste Lua snippet free of any `tools.` prefix.
pub fn format_entry(gpa: Allocator, entry: CapabilityEntry) Allocator.Error![]u8 {
    const clean_sum = try canonicalize_snippet(gpa, entry.summary);
    defer gpa.free(clean_sum);
    const clean_ex = try canonicalize_snippet(gpa, entry.example);
    defer gpa.free(clean_ex);
    const clean_sig = try canonicalize_snippet(gpa, entry.signature);
    defer gpa.free(clean_sig);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const header = try std.fmt.allocPrint(gpa, "{s} [{s}] - ", .{
        entry.name,
        @tagName(entry.kind),
    });
    defer gpa.free(header);

    const sig_prefix = "\n  sig: ";
    const ex_prefix = "\n  ex:  ";
    const fixed_overhead = header.len + sig_prefix.len + ex_prefix.len;

    if (fixed_overhead + clean_sum.len + clean_sig.len + clean_ex.len <= MAX_ENTRY_CHARS) {
        try out.appendSlice(gpa, header);
        try out.appendSlice(gpa, clean_sum);
        try out.appendSlice(gpa, sig_prefix);
        try out.appendSlice(gpa, clean_sig);
        try out.appendSlice(gpa, ex_prefix);
        try out.appendSlice(gpa, clean_ex);
        assert(out.items.len <= MAX_ENTRY_CHARS);
        return try out.toOwnedSlice(gpa);
    }

    // Budget remaining bytes deterministically across summary, signature, and example.
    if (fixed_overhead >= MAX_ENTRY_CHARS) {
        try append_clipped(gpa, &out, header, MAX_ENTRY_CHARS);
        assert(out.items.len <= MAX_ENTRY_CHARS);
        return try out.toOwnedSlice(gpa);
    }
    const budget = MAX_ENTRY_CHARS - fixed_overhead;
    const sum_budget = @min(clean_sum.len, budget / 3);
    const rem_after_sum = budget - sum_budget;
    const sig_budget = @min(clean_sig.len, rem_after_sum / 2);
    const ex_budget = rem_after_sum - sig_budget;

    try out.appendSlice(gpa, header);
    try append_clipped(gpa, &out, clean_sum, sum_budget);
    try out.appendSlice(gpa, sig_prefix);
    try append_clipped(gpa, &out, clean_sig, sig_budget);
    try out.appendSlice(gpa, ex_prefix);
    try append_clipped(gpa, &out, clean_ex, ex_budget);

    assert(out.items.len <= MAX_ENTRY_CHARS);
    return try out.toOwnedSlice(gpa);
}

/// Formats a concise category index grouped by `CapabilityKind` (used for empty `help("")`).
pub fn format_category_index(
    gpa: Allocator,
    catalog: []const CapabilityEntry,
    kind_filter: ?CapabilityKind,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "Capabilities by category:\n");
    const all_kinds = [_]CapabilityKind{ .builtin, .mcp, .plugin };
    var any_printed = false;

    for (all_kinds) |k| {
        if (kind_filter) |want| {
            if (want != k) continue;
        }
        var count: usize = 0;
        for (catalog) |entry| {
            if (entry.kind == k) count += 1;
        }
        if (count == 0) continue;
        any_printed = true;

        const label = try std.fmt.allocPrint(gpa, "- {s} ({d}): ", .{ @tagName(k), count });
        defer gpa.free(label);
        try out.appendSlice(gpa, label);

        var shown: usize = 0;
        for (catalog) |entry| {
            if (entry.kind != k) continue;
            if (shown > 0) try out.appendSlice(gpa, ", ");
            try out.appendSlice(gpa, entry.name);
            shown += 1;
            if (shown >= MAX_TOP_K and count > shown) {
                const more = try std.fmt.allocPrint(gpa, ", +{d} more", .{count - shown});
                defer gpa.free(more);
                try out.appendSlice(gpa, more);
                break;
            }
        }
        try out.append(gpa, '\n');
    }

    if (!any_printed) {
        try out.appendSlice(gpa, "(none)\n");
    }
    try out.appendSlice(
        gpa,
        "Next step: call help(\"<keyword>\") or help(\"<keyword>\", {kind=\"mcp\"}) " ++
            "for signatures and snippets; contract(\"<name>\") gives the fields as data.",
    );
    return try out.toOwnedSlice(gpa);
}

/// End-to-end helper: searches `catalog` for `raw_query` and renders compact output.
pub fn format_help(
    gpa: Allocator,
    catalog: []const CapabilityEntry,
    raw_query: []const u8,
    options: SearchOptions,
) SearchError![]u8 {
    const trimmed = std.mem.trim(u8, raw_query, " \t\r\n");
    var result = try search_capabilities(gpa, catalog, trimmed, options);
    defer result.deinit(gpa);

    if (trimmed.len == 0) {
        return try format_category_index(gpa, catalog, options.kind);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (result.matches.len == 0) {
        const header = try std.fmt.allocPrint(
            gpa,
            "No capabilities matched \"{s}\".",
            .{trimmed},
        );
        defer gpa.free(header);
        try out.appendSlice(gpa, header);
        if (result.suggestions.len > 0) {
            try out.appendSlice(gpa, " Closest: ");
            for (result.suggestions, 0..) |sug, idx| {
                if (idx > 0) try out.appendSlice(gpa, ", ");
                try out.appendSlice(gpa, catalog[sug.index].name);
            }
            try out.append(gpa, '.');
        }
        try out.appendSlice(
            gpa,
            "\nNext step: call help(\"\") to browse categories, or retry with a broader keyword.",
        );
        return try out.toOwnedSlice(gpa);
    }

    for (result.matches, 0..) |m, idx| {
        if (idx > 0) try out.append(gpa, '\n');
        const rendered = try format_entry(gpa, catalog[m.index]);
        defer gpa.free(rendered);
        try out.appendSlice(gpa, rendered);
    }
    return try out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn test_catalog() [BUILTIN_CAPABILITIES.len + 2]CapabilityEntry {
    var all: [BUILTIN_CAPABILITIES.len + 2]CapabilityEntry = undefined;
    @memcpy(all[0..BUILTIN_CAPABILITIES.len], &BUILTIN_CAPABILITIES);
    all[BUILTIN_CAPABILITIES.len] = .{
        .name = "github.create_pr",
        .kind = .mcp,
        .summary = "Open a GitHub pull request on a repository.",
        .signature = "github.create_pr{repo, title, head, base}",
        .example = "github.create_pr{repo=\"org/app\", title=\"Fix\", " ++
            "head=\"feat\", base=\"main\"}",
        .tags = &.{ "github", "pr", "pull_request", "review", "git" },
        .args = &.{ "repo", "title", "head", "base" },
    };
    all[BUILTIN_CAPABILITIES.len + 1] = .{
        .name = "lint_plugin",
        .kind = .plugin,
        .summary = "Run project custom style lint checks via plugin.",
        .signature = "lint_plugin{paths}",
        .example = "lint_plugin{paths={\"src\"}}",
        .tags = &.{ "lint", "style", "custom" },
        .args = &.{"paths"},
    };
    return all;
}

test "capability_search: exact match ranks first and formats compactly" {
    const gpa = testing.allocator;
    const cat = test_catalog();

    var res = try search_capabilities(gpa, &cat, "git", .{});
    defer res.deinit(gpa);
    try testing.expect(res.matches.len >= 1);
    try testing.expectEqualStrings("git", cat[res.matches[0].index].name);

    const rendered = try format_entry(gpa, cat[res.matches[0].index]);
    defer gpa.free(rendered);
    try testing.expect(rendered.len <= MAX_ENTRY_CHARS);
    try testing.expect(std.mem.indexOf(u8, rendered, "tools.") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "git [builtin]") != null);
}

test "capability_search: multi-word intent matches staged diff, replace regex, github pr" {
    const gpa = testing.allocator;
    const cat = test_catalog();

    // "staged diff" -> git
    {
        var res = try search_capabilities(gpa, &cat, "staged diff", .{});
        defer res.deinit(gpa);
        try testing.expect(res.matches.len >= 1);
        try testing.expectEqualStrings("git", cat[res.matches[0].index].name);
    }

    // "replace regex" -> edit
    {
        var res = try search_capabilities(gpa, &cat, "replace regex", .{});
        defer res.deinit(gpa);
        try testing.expect(res.matches.len >= 1);
        try testing.expectEqualStrings("edit", cat[res.matches[0].index].name);
    }

    // "github pr" -> MCP github.create_pr matches
    {
        var res = try search_capabilities(gpa, &cat, "github pr", .{});
        defer res.deinit(gpa);
        try testing.expect(res.matches.len >= 1);
    }
}

test "capability_search: kind filter isolates mcp and plugin entries and enforces top-K cap" {
    const gpa = testing.allocator;
    const cat = test_catalog();

    try testing.expectEqual(CapabilityKind.mcp, try parse_capability_kind("mcp"));
    try testing.expectEqual(CapabilityKind.plugin, try parse_capability_kind("plugin"));
    try testing.expectError(error.UnknownCapabilityKind, parse_capability_kind("unknown"));

    // Filter to MCP only.
    {
        var res = try search_capabilities(gpa, &cat, "github pr", .{ .kind = .mcp });
        defer res.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), res.matches.len);
        try testing.expectEqualStrings("github.create_pr", cat[res.matches[0].index].name);
    }

    // Filter to plugin only.
    {
        var res = try search_capabilities(gpa, &cat, "lint", .{ .kind = .plugin });
        defer res.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), res.matches.len);
        try testing.expectEqualStrings("lint_plugin", cat[res.matches[0].index].name);
    }
    // Limit clamps to MAX_TOP_K (10) even when caller asks for more.
    {
        var res = try search_capabilities(gpa, &cat, "src", .{ .limit = 50 });
        defer res.deinit(gpa);
        try testing.expect(res.matches.len <= MAX_TOP_K);
    }
}

test "capability_search: empty query returns concise category index" {
    const gpa = testing.allocator;
    const cat = test_catalog();

    const index_text = try format_help(gpa, &cat, "   ", .{});
    defer gpa.free(index_text);

    try testing.expect(std.mem.indexOf(u8, index_text, "Capabilities by category:") != null);
    try testing.expect(std.mem.indexOf(u8, index_text, "- builtin (") != null);
    try testing.expect(std.mem.indexOf(u8, index_text, "- mcp (1): github.create_pr") != null);
    try testing.expect(std.mem.indexOf(u8, index_text, "- plugin (1): lint_plugin") != null);
    try testing.expect(std.mem.indexOf(u8, index_text, "Next step:") != null);
}

test "capability_search: zero matches returns closest suggestions and Next step guidance" {
    const gpa = testing.allocator;
    const cat = test_catalog();

    const text = try format_help(gpa, &cat, "zzzzqxqv", .{});
    defer gpa.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "No capabilities matched \"zzzzqxqv\".") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Closest:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nNext step: ") != null);
}

test "capability_search: strips tools. prefix and enforces 500-char entry cap and limits" {
    const gpa = testing.allocator;

    // Canonicalize strips tools. prefix from plugin snippet.
    const cat = test_catalog();
    const plugin_entry = cat[BUILTIN_CAPABILITIES.len + 1];
    const rendered_plugin = try format_entry(gpa, plugin_entry);
    defer gpa.free(rendered_plugin);
    try testing.expect(std.mem.indexOf(u8, rendered_plugin, "tools.") == null);
    try testing.expect(std.mem.indexOf(u8, rendered_plugin, "lint_plugin{paths=") != null);

    // Oversized entry is deterministically capped at MAX_ENTRY_CHARS (500).
    const long_buf: [400]u8 = @splat('a');
    var ex_buf: [406]u8 = undefined;
    @memcpy(ex_buf[0..6], "tools.");
    @memcpy(ex_buf[6..], &long_buf);
    const huge: CapabilityEntry = .{
        .name = "huge_tool",
        .kind = .mcp,
        .summary = &long_buf,
        .signature = &long_buf,
        .example = &ex_buf,
    };
    const rendered_huge = try format_entry(gpa, huge);
    defer gpa.free(rendered_huge);
    try testing.expect(rendered_huge.len <= MAX_ENTRY_CHARS);
    try testing.expect(std.mem.indexOf(u8, rendered_huge, "tools.") == null);

    // Query length limit fails closed.
    const oversized_query: [MAX_QUERY_BYTES + 1]u8 = @splat('q');
    try testing.expectError(
        error.QueryTooLong,
        search_capabilities(gpa, &cat, &oversized_query, .{}),
    );
}

test "capability_search: built-in subagent.fix, glossary, rules" {
    const gpa = testing.allocator;

    // Every built-in entry fits unclipped inside MAX_ENTRY_CHARS with zero `tools.` prefixes.
    for (BUILTIN_CAPABILITIES) |entry| {
        const rendered = try format_entry(gpa, entry);
        defer gpa.free(rendered);
        try testing.expect(rendered.len <= MAX_ENTRY_CHARS);
        try testing.expect(std.mem.indexOf(u8, rendered, "tools.") == null);
    }

    // Category index has zero `tools.` prefixes.
    {
        const idx = try format_help(gpa, &BUILTIN_CAPABILITIES, "", .{});
        defer gpa.free(idx);
        try testing.expect(std.mem.indexOf(u8, idx, "tools.") == null);
    }

    // workflow entry matches both "workflow" and "zon" queries.
    for ([_][]const u8{ "workflow", "zon" }) |q| {
        const out = try format_help(gpa, &BUILTIN_CAPABILITIES, q, .{ .limit = 1 });
        defer gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "workflow.catalog{") != null);
        try testing.expect(std.mem.indexOf(u8, out, "workflow.start") != null);
        try testing.expect(std.mem.indexOf(u8, out, "tools.") == null);
    }

    // glossary entry includes core Ymir terms.
    {
        const out = try format_help(gpa, &BUILTIN_CAPABILITIES, "glossary", .{ .limit = 1 });
        defer gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "glossary [builtin]") != null);
        try testing.expect(std.mem.indexOf(u8, out, "tools.") == null);
        for ([_][]const u8{
            "script",               "qid",     "lane", "check{}", "run{}", "help()",
            "continue{run=\"rN\"}", "claim{}",
        }) |term| {
            try testing.expect(std.mem.indexOf(u8, out, term) != null);
        }
    }

    // rules entry includes routing & common-sense guardrails.
    {
        const out = try format_help(gpa, &BUILTIN_CAPABILITIES, "rules", .{ .limit = 1 });
        defer gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "rules [builtin]") != null);
        try testing.expect(std.mem.indexOf(u8, out, "tools.") == null);
        for ([_][]const u8{
            "When X -> use Y",
            "read before edit",
            "minimal diff",
            "verify",
            "privacy/safety",
        }) |rule| {
            try testing.expect(std.mem.indexOf(u8, out, rule) != null);
        }
    }
}

test "capability_search: help(workflow) and help(subagent) point to workflow.* surface" {
    const gpa = testing.allocator;
    const out = try format_help(gpa, &BUILTIN_CAPABILITIES, "subagent", .{ .limit = 3 });
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "workflow.catalog{") != null);
    try testing.expect(std.mem.indexOf(u8, out, "workflow.start|run{") != null);
    try testing.expect(std.mem.indexOf(u8, out, "workflow.wait{") != null);
    try testing.expect(std.mem.indexOf(u8, out, "workflow.status{") != null);
    try testing.expect(std.mem.indexOf(u8, out, "workflow.cancel{") != null);
    try testing.expect(std.mem.indexOf(u8, out, "ex: subagent{}") == null);
    try testing.expect(std.mem.indexOf(u8, out, "ex:  subagent{}") == null);
    try testing.expect(has_builtin("workflow"));
    try testing.expect(!has_builtin("nonexistent_custom_plugin"));
}
