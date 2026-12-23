//! On-demand codemode topic cards (loaded like skills via `help{load="<topic>"}`).
//! Pure data with enum-indexed lookups and zero runtime dependencies.

const std = @import("std");
const policy_layers = @import("../policy/layers.zig");
const prompts = @import("codemode.zig");

pub const Capability = policy_layers.Capability;
pub const CapabilitySet = policy_layers.CapabilitySet;

/// Closed set of non-core codemode topic cards loadable on demand.
pub const Topic = enum(u8) {
    http,
    db,
    db_session,
    db_project,
    db_planner,
    db_ymir,
    mcp,
    workflow,
    subagent,
    plan,
    git,
    fs,
    expect,
    lessons,
    data,
    regex,
    waits,

    pub fn name(topic: Topic) []const u8 {
        return @tagName(topic);
    }

    /// Governing access-policy capability for this topic, or `null` if always available.
    pub fn capability(topic: Topic) ?Capability {
        return switch (topic) {
            .http => .http,
            .mcp => .mcp,
            .workflow, .subagent => .subagent,
            .git => .git,
            .db,
            .db_session,
            .db_project,
            .db_planner,
            .db_ymir,
            .plan,
            .expect,
            .lessons,
            .data,
            .regex,
            .waits,
            .fs,
            => null,
        };
    }
    pub fn is_disabled(topic: Topic, disabled_caps: CapabilitySet) bool {
        const cap = topic.capability() orelse return false;
        return disabled_caps.contains(cap);
    }
};

pub const TopicSet = std.EnumSet(Topic);

/// Comma-separated list of enabled topic names. Zero-alloc fast path when `disabled_caps` is empty.
pub fn valid_names_csv(
    arena: std.mem.Allocator,
    disabled_caps: CapabilitySet,
) std.mem.Allocator.Error![]const u8 {
    if (disabled_caps.count() == 0) return VALID_NAMES_CSV;
    var out: std.ArrayList(u8) = .empty;
    for (ALL) |topic| {
        if (topic.is_disabled(disabled_caps)) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, topic.name());
    }
    return out.items;
}
pub const Card = struct {
    topic: Topic,
    title: []const u8,
    summary: []const u8,
    body: []const u8,
};

pub const ALL = std.enums.values(Topic);

pub const VALID_NAMES_CSV =
    "http, db, db_session, db_project, db_planner, db_ymir, mcp, workflow, subagent, " ++
    "plan, git, expect, lessons, data, regex, waits";

const ALIASES = std.StaticStringMap(Topic).initComptime(.{
    .{ "http", .http },
    .{ "https", .http },
    .{ "http.get", .http },
    .{ "http.post", .http },
    .{ "http.put", .http },
    .{ "http.patch", .http },
    .{ "http.delete", .http },
    .{ "web", .http },
    .{ "db", .db },
    .{ "sqlite", .db },
    .{ "sql", .db },
    .{ "db_session", .db_session },
    .{ "db:session", .db_session },
    .{ "session", .db_session },
    .{ "session.db", .db_session },
    .{ "transcript", .db_session },
    .{ "db_project", .db_project },
    .{ "db:project", .db_project },
    .{ "project", .db_project },
    .{ "project.db", .db_project },
    .{ "db_planner", .db_planner },
    .{ "db:planner", .db_planner },
    .{ "planner", .db_planner },
    .{ "planner.db", .db_planner },
    .{ "db_ymir", .db_ymir },
    .{ "db:ymir", .db_ymir },
    .{ "ymir", .db_ymir },
    .{ "ymir.db", .db_ymir },
    .{ "mcp", .mcp },
    .{ "workflow", .workflow },
    .{ "workflows", .workflow },
    .{ "subagent", .subagent },
    .{ "subagents", .subagent },
    .{ "agent", .subagent },
    .{ "agents", .subagent },
    .{ "plan", .plan },
    .{ "plans", .plan },
    .{ "checklist", .plan },
    .{ "git", .git },
    .{ "fs", .fs },
    .{ "filesystem", .fs },
    .{ "file_ops", .fs },
    .{ "mv", .fs },
    .{ "cp", .fs },
    .{ "mkdir", .fs },
    .{ "rm", .fs },
    .{ "rmdir", .fs },
    .{ "move", .fs },
    .{ "copy", .fs },
    .{ "delete", .fs },
    .{ "rename", .fs },
    .{ "stat", .fs },
    .{ "disk_free", .fs },
    .{ "chmod", .fs },
    .{ "ln", .fs },
    .{ "symlink", .fs },
    .{ "touch", .fs },
    .{ "du", .fs },
    .{ "sha256", .fs },
    .{ "hash", .fs },
    .{ "checksum", .fs },
    .{ "which", .fs },
    .{ "diff", .fs },
    .{ "tar", .fs },
    .{ "unzip", .fs },
    .{ "zip", .fs },
    .{ "archive", .fs },
    .{ "expect", .expect },
    .{ "errors", .expect },
    .{ "lessons", .lessons },
    .{ "lesson", .lessons },
    .{ "decisions", .lessons },
    .{ "backlog", .lessons },
    .{ "data", .data },
    .{ "helpers", .data },
    .{ "pick", .data },
    .{ "filter", .data },
    .{ "map", .data },
    .{ "toon", .data },
    .{ "regex", .regex },
    .{ "re", .regex },
    .{ "patterns", .regex },
    .{ "waits", .waits },
    .{ "wait", .waits },
    .{ "wait_for", .waits },
    .{ "jobs", .waits },
    .{ "background", .waits },
    .{ "procs", .waits },
});

/// Parses a topic name or canonical alias into `Topic` (case-insensitive ASCII).
pub fn parse(raw: []const u8) ?Topic {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 32) return null;
    var buf: [32]u8 = undefined;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return ALIASES.get(buf[0..trimmed.len]);
}

/// Maps a `help{db="..."}` target (built-in DB name, session/run ID, or external `.db` path)
/// to its focused DB card.
pub fn for_db(raw: []const u8) Topic {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .db;
    if (std.mem.startsWith(u8, trimmed, "s_") or std.mem.startsWith(u8, trimmed, "yw_")) {
        return .db_session;
    }
    if (parse(trimmed)) |topic| {
        return switch (topic) {
            .db, .db_session, .db_project, .db_planner, .db_ymir => topic,
            else => .db,
        };
    }
    return .db;
}
/// Returns the pure-data card for `topic` (exhaustive switch over `Topic`).
pub fn card(topic: Topic) Card {
    return switch (topic) {
        .http => .{
            .topic = .http,
            .title = "HTTP egress (http{} / http.<verb>{})",
            .summary = "Vault-backed HTTPS client with redaction, r.json auto-parse, and caps.",
            .body =
            \\Signature:
            \\  http{url, method?="GET"|"POST"|"PUT"|"PATCH"|"DELETE"|"HEAD", headers?, query?,
            \\       body?, json?, body_kind?="none"|"text"|"json"|"form", credentials?|auth?,
            \\       timeout_ms?=30000, max_response_bytes?=262144}
            \\  Shorthands: http("https://..."), http.get|post|put|patch|delete|head("url", opts?)
            \\Returns: {ok, status, headers, body, json?, truncated, redacted, text}
            \\Limits & defaults:
            \\  - timeout_ms: default 30000 (min 100, max 120000).
            \\  - max_response_bytes: default 262144 (256 KiB), hard cap 4194304 (4 MiB).
            \\  - r.json is auto-decoded ONLY when untruncated and valid JSON (else nil).
            \\  - Never pass r.text to json.decode (it has a status header); use r.json/r.body.
            \\  - Always check r.truncated on large payloads; raise max_response_bytes <= 4194304.
            \\  - Pass expect="any" to handle network/validation errors without throwing.
            \\Recipe:
            \\  local r = http.get{url="https://api.github.com/repos/org/repo",
            \\    headers={Accept="application/vnd.github+json"}, max_response_bytes=1048576}
            \\  if r.truncated then error("still truncated at " .. #r.body .. "B") end
            \\  local data = r.json or json.decode(r.body); return { name = data.full_name }
            ,
        },
        .db => .{
            .topic = .db,
            .title = "SQLite & Ymir DB queries (db{target=..., from=..., sql=...}, scope & limits)",
            .summary = "SQLite mode, built-in DB cards (help{db=...}), Ymir entities, and limits.",
            .body =
            \\SQLite mode (target= is required for SQLite DBs; table names are singular):
            \\  db{target="project"|"planner"|"ymir"|"session"|"<session_or_run_id>"|"path.db",
            \\     schema?=true, sql?, from?, args?, limit?=200, project?, of?}
            \\  -> {rows={{col=val}}, count, more, qid?, columns?, text}
            \\  - schema=true prints tables and columns of that DB (ALWAYS call before sql= on unknown DB).
            \\  - sql="SELECT ..." runs 1 read-only SELECT (or PRAGMA table_info); args={...} binds ?.
            \\  - from="<table>" accepts where/select/order/limit on 1 table just like entity mode.
            \\Load a focused DB card (exact tables, scope, optimized SQL snippets; auto-deduped):
            \\  - help{db="session"} (or help{load="db_session"}): session.db, agent_message, transcript{}.
            \\  - help{db="project"} (or help{load="db_project"}): project.db, runs, reports, handoffs, of=.
            \\  - help{db="planner"} (or help{load="db_planner"}): planner.db, plans, steps, backlog/requests.
            \\  - help{db="ymir"}    (or help{load="db_ymir"}):    ymir.db, usage_ledger, ask_log, model_price.
            \\Limits & 4000-byte cell cap:
            \\  - limit: default 200, max 2000; credential columns are refused.
            \\  - Cells past 4000 bytes are cut (breaks json.decode!):
            \\    * Entity mode: cells past 4000B are truncated; query SQLite directly for full blobs.
            \\    * SQL mode: extract inside SQL with json_extract(col,'$.k'), json_each(...),
            \\      substr(col,1,300), or octet_length(col) so each row stays small in 1 query.
            \\Session-tree scope (BOTH SQLite & Entity modes):
            \\  - Scoped to YOUR OWN session tree by default (0 rows in a fresh session with no children).
            \\  - Unscoped: db{from="sessions"} (machine-wide), lessons, backlog, project lesson/setting.
            \\  - Cross-session: list IDs via db{from="sessions"}, then pass of="<session_or_run_id>"
            \\    on either mode, or target="<session_or_run_id>" for its session.db.
            \\  - Guard empty results before indexing: if r.rows[1] then ... or r:first().
            \\Entity names (from=, plural, no target=):
            \\  - Ymir data: sessions, runs, reports, handoffs, plans, steps, backlog, requests, lessons,
            \\    events, mail, decisions, messages.
            \\  - Git & ops: commits, diff, hunks, blame, status, branches, procs, diagnostics, logs.
            \\External DB recipe (1 call: schema + bounded query):
            \\  local s = db{target="app.db", schema=true}
            \\  local r = db{target="app.db",
            \\    sql="SELECT id, json_extract(meta,'$.tag') AS tag FROM items LIMIT ?", args={20}}
            \\  return { schema = s, rows = r }
            ,
        },
        .db_session => .{
            .topic = .db_session,
            .title = "Session DB & transcript{} (db=\"session\" | \"<session_or_run_id>\")",
            .summary = "session.db tables, transcript{}, and optimized json_each/substr SQL recipes.",
            .body =
            \\Strict tables of db="session" or db="<session_or_run_id>" (CLOSED WORLD -- NO "transcript"
            \\or "messages" SQL table; use agent_message/item in SQL or call transcript{}):
            \\  - agent_message(n, at, data, ctx_window) -- data JSON ({role, content:[...], isError})
            \\  - item(id, seq, kind, data) -- tool_call/agent_message/reasoning/user_message
            \\  - event(seq, type, turn, item, author, at, data)
            \\  - provider_request(n, kind, request_start_ms, request_end_ms, first_token_ms)
            \\  - meta(k, id, parent, fork_seq, fork_item, created, title)
            \\  - inbox(id, at, sender, text, urgent, call, reply_to, read, hops, chain)
            \\  - queue(id, pos, mode, author, text, images, at)
            \\  - setting(key, value, author, at) (current session only)
            \\  - policy_event(id, at, run, call_id, tool, action, decision, rule, layer, answer,
            \\    answered_by, answered_at, note) (current session only)
            \\transcript{} (simplest message reader; NOT a SQL table):
            \\  transcript{id?="session", last?, limit?=50, grep?, role?="user"|"assistant"|"toolResult",
            \\             tool?} -> {items={{n,at,role,tool?,is_error,text}}, more, text}
            \\Cell limits: cells >4000B are truncated in results, and cells >1 MiB throw on scan/LIKE.
            \\  NEVER SELECT raw `data`; filter with `octet_length(data) < 500000` and slice in SQL via
            \\  json_extract() + json_each() + substr().
            \\Optimized recipes:
            \\  -- 1) Tool errors from agent_message (1 query, zero overflow):
            \\  return db{target="session", sql=[=sql[
            \\    SELECT m.n, substr(json_extract(c.value, '$.text'), 1, 300) AS err
            \\    FROM agent_message m, json_each(m.data, '$.content') c
            \\    WHERE octet_length(m.data) < 500000
            \\      AND json_extract(m.data, '$.role') = 'toolResult'
            \\      AND json_extract(m.data, '$.isError') = 1
            \\    ORDER BY m.n DESC LIMIT 20
            \\  ]=sql]}
            \\  -- 2) Recent codemode tool_call scripts/errors from item:
            \\  return db{target="<run_id>", sql=[=sql[
            \\    SELECT seq, json_extract(data, '$.status') AS st,
            \\           substr(json_extract(data, '$.data.args.code'), 1, 200) AS code
            \\    FROM item
            \\    WHERE kind = 'tool_call' AND octet_length(data) < 500000
            \\      AND json_extract(data, '$.data.tool') = 'codemode'
            \\    ORDER BY seq DESC LIMIT 15
            \\  ]=sql]}
            \\  -- 3) Quick transcript slice (no SQL needed):
            \\  return { errs = transcript{id="session", role="toolResult", grep="[script error]", last=15} }
            ,
        },
        .db_project => .{
            .topic = .db_project,
            .title = "Project DB & Ymir entities (db=\"project\", runs, reports, handoffs, of=)",
            .summary = "project.db tables, session-tree scoping with of=, and optimized run/handoff queries.",
            .body =
            \\Strict tables of db="project" (CLOSED WORLD; singular table names):
            \\  - run(id, parent, name, state, created, ended, data, session)
            \\  - run_result | run_summary | run_test | event(seq, at, run, kind, text) | mail | kv
            \\  - lesson | setting (unscoped project-wide)
            \\Entity mode (plural, no target=): runs, reports, handoffs, sessions, lessons, events, mail.
            \\  - db{from="<entity>", schema=true} shows exact cols; sessions uses `updated` (not `created`).
            \\Scope (BOTH entity & SQL): scoped to YOUR OWN session tree by default (0 rows if fresh).
            \\  Pass of=sid (from db{from="sessions"}) on entity mode or db{target="project", of=sid, sql=...}.
            \\Optimized recipes:
            \\  -- 1) Handoff for a run:
            \\  return db{from="handoffs"}:where{run="<run_id>"}
            \\  -- 2) Cross-session runs (guard empty rows with :first()):
            \\  local ss = db{from="sessions"}:sort_by("-updated"):take(5)
            \\  local sid = ss:first() and ss.rows[1].id
            \\  return { sessions = ss, runs = sid and db{from="runs", of=sid}:sort_by("-created"):take(15) or nil }
            \\  -- 3) Aggregate runs by state without reading data blobs:
            \\  return db{target="project", of=sid, sql="SELECT state, COUNT(*) AS n FROM run GROUP BY state ORDER BY n DESC"}
            ,
        },
        .db_planner => .{
            .topic = .db_planner,
            .title = "Planner DB (db=\"planner\", plans, steps, backlog, requests)",
            .summary = "planner.db tables, backlog/requests entity rule, and optimized plan queries.",
            .body =
            \\Strict tables of db="planner" (CLOSED WORLD; singular table names):
            \\  - plan | step | criterion | decision | entry | link | plan_seq | run_verdict
            \\  - Table is "plan", NEVER "planner" or "plans".
            \\  - NO "backlog" or "requests" SQL table here: use entity mode
            \\    db{from="backlog"}:where{state="open"} and db{from="requests"}.
            \\Scope:
            \\  - planner.db tables (and entities plans/steps/decisions/requests) are scoped to YOUR OWN
            \\    session tree by default; pass of="<session_id>" for another session.
            \\  - db{from="backlog"} is project-wide (unscoped).
            \\Optimized recipes:
            \\  -- 1) Open backlog filtered by tag + open plans in 1 script:
            \\  return {
            \\    backlog = db{from="backlog"}:where{state="open", text={contains="[ui]"}}:take(30),
            \\    plans = db{from="plans"}:sort_by("-id"):take(10),
            \\  }
            \\
            \\  -- 2) Plan step summary in SQL (compact columns, no blob bloat):
            \\  return db{
            \\    target = "planner",
            \\    sql = "SELECT plan_id, seq, state, substr(title, 1, 80) AS title FROM step ORDER BY plan_id DESC, seq LIMIT 40",
            \\  }
            ,
        },
        .db_ymir => .{
            .topic = .db_ymir,
            .title = "Ymir global DB (db=\"ymir\", usage_ledger, ask_log, model_price, queue)",
            .summary = "ymir.db tables, scoping, and optimized cost/token aggregation recipes.",
            .body =
            \\Strict tables of db="ymir" (CLOSED WORLD; singular table names):
            \\  - usage_ledger(id, ts_ms, project_id, project_path, session_id, root_session_id,
            \\    run_id, provider, model, rate_model, kind, speed, model_calls, input_tokens,
            \\    cache_read_tokens, cache_write_tokens, cache_write_1h_tokens, output_tokens,
            \\    reasoning_tokens, reported_cost_usd, dedupe_key)
            \\  - ask_log(at, cwd, session, key, question, answer) | kv(key, value, at)
            \\  - model_price(provider, model, kind, source_url, currency, unit, fetched_at, state,
            \\    snapshot) | queue(session, pos, text, at)
            \\Scope:
            \\  - queue, ask_log, and usage_ledger are scoped to YOUR OWN session tree by default; pass
            \\    of="<session_id>" to inspect another session's ledger.
            \\Optimized recipes (aggregate in SQL instead of fetching hundreds of rows):
            \\  -- 1) Discover exact columns + inspect pricing table:
            \\  return {
            \\    schema = db{target="ymir", schema=true},
            \\    prices = db{target="ymir", from="model_price"}:take(30),
            \\  }
            \\
            \\  -- 2) Aggregate token usage by model in SQL:
            \\  return db{
            \\    target = "ymir",
            \\    sql = [=sql[
            \\      SELECT model, COUNT(*) AS calls,
            \\             SUM(input_tokens) AS inp, SUM(output_tokens) AS outp
            \\      FROM usage_ledger GROUP BY model ORDER BY calls DESC LIMIT 20
            \\    ]=sql],
            \\  }
            ,
        },
        .mcp => .{
            .topic = .mcp,
            .title = "MCP tools (mcp.<server>.<tool>{})",
            .summary = "Discover and call connected MCP server tools with exact schema signatures.",
            .body =
            \\Discovery (do this before guessing params):
            \\  - help{kind="mcp"} lists connected MCP tools with schema params.
            \\  - signature("mcp.<server>.<tool>") shows exact args; contract(...) gives data.
            \\  - Hyphenated names work as snake_case (mcp.srv.my_tool) or mcp.srv["my-tool"].
            \\Limits & behavior:
            \\  - Pending MCP servers wait on demand when called or queried via help("mcp").
            \\  - Pass expect="any" to receive errors as data instead of stopping the script.
            \\Recipe:
            \\  return { tools = help{kind="mcp"} }
            \\  -- then call with exact schema fields:
            \\  -- local r = mcp.context7.resolve_library_id{libraryName="zig", query="Io"}
            ,
        },
        .workflow => .{
            .topic = .workflow,
            .title = "Declarative .zon workflows & workflow.* runtime",
            .summary = "3-tier .zon/.lua workflows, Lua callbacks, nested workflows, loops, " ++
                "remote targets, and authoring guide.",
            .body = "API (unified workflow.* namespace; no global subagent in codemode):\n" ++
                "  workflow.catalog{match?, tag?, tier?} -> {workflows, count, text}\n" ++
                "  workflow.start{name|path|code, args?, idempotency_key?} -> " ++
                "{run, text} (main)\n" ++
                "  workflow.run{name|path|code, args?, inline?, idempotency_key?} -> " ++
                "{run, text}\n" ++
                "  workflow.wait{ids, mail?, seconds?} -> {[id]={state,report?,verdict?,text}}\n" ++
                "  workflow.status{id?, activity?, brief?, minutes?} -> {..., text}\n" ++
                "  workflow.cancel{id, force?, reason?} -> {text}\n" ++
                "  workflow.handoff{id, model?, effort?, restart?, text?} -> {text}\n" ++
                "  workflow.list{ids?, state?, match?, limit?} -> rows, text\n" ++
                "  workflow.cleanup{ids?|filters?, dry?, expect?, discard?} -> {runs, text}\n" ++
                "  workflow.resume{ref} -> {run, text} | " ++
                "workflow.patch{run, code} -> {run, text}\n" ++
                prompts.HIERARCHY ++
                "3-tier discovery (first match wins; fail-closed on syntax error):\n" ++
                "  1. Project: <workspace>/.ymir/workflows/<name>.{zon,lua}\n" ++
                "  2. User:    ~/.ymir/workflows/<name>.{zon,lua}\n" ++
                "  3. Bundled Tier-3 .zon defaults (no Zig compiler needed on target host):" ++
                prompts.NATIVE_WORKFLOW_ARGS ++ "\n" ++
                "  Common args: " ++ prompts.NATIVE_ARGS_COMMON ++ "\n" ++
                "Declarative .zon schema (strict closed-world, parsed natively by server):\n" ++
                "  Root: name?, description?, when? (routing hint), tags?:string[], " ++
                "inputs?:{name,description?,required?,default?}[], callbacks?:\"<file>.lua\" " ++
                "(relative to .ymir/workflows/), target?:\"local\"|\"<host>\", " ++
                "inline?:bool, max_revisions?:u32, entry?:string, stages:StageSpec[].\n" ++
                "  StageKind:\n" ++
                "    .agent    -- role (.code|.fix|.review|.investigate|.design|.docs|.eval), " ++
                "task, of?, model?, effort?, worktree?, target?\n" ++
                "    .workflow -- nested workflow: workflow=\"<name>\", " ++
                "args=\"Lua table expr\", target? (depth cap 8)\n" ++
                "    .check    -- deterministic host check{run=...}, of?\n" ++
                "    .gate     -- human decide{question, options?, approve?}\n" ++
                "    .parallel -- fan-out branches (agent or nested workflow), " ++
                "policy=.all_ok|.any_ok\n" ++
                "    .script   -- pure deterministic Lua (zero LLM; ctx, args, cb, " ++
                "data helpers)\n" ++
                "    .loop     -- bounded loop (max_iterations<=64): foreach | while_expr | " ++
                "until_expr + body (workflow | role+task | script)\n" ++
                "  Templates: {task}, {prev}, {feedback}, {item}, {index}, {stage.<id>}.\n" ++
                "  Callbacks (syntax-checked at load; expr or block): before, validate, next " ++
                "(returns next stage id / 'done' / 'block'), plus cb.<fn> from callbacks .lua.\n" ++
                "  Authoring & porting from Warp/GitHub Actions/LangGraph/Ralph loops:\n" ++
                "    Load skill{load=\"workflow-authoring\"} for templates and recipes.\n",
        },
        .subagent => .{
            .topic = .subagent,
            .title = "Delegation moved to workflow.* (internal subagent in workflow scripts)",
            .summary = "Top-level subagent.<verb> was removed from codemode; use workflow.*.",
            .body = prompts.HIERARCHY ++
                "Top-level global `subagent` was removed from model codemode.\n" ++
                "Use workflow.catalog{} to find a workflow and " ++
                "workflow.start{name=..., args=...}\n" ++
                "to run it, and workflow.wait/status/cancel/handoff/list/cleanup " ++
                "to manage runs.\n" ++
                "Inside deterministic workflow Lua scripts (workflow/runtime.zig), " ++
                "subagent.start{}\n" ++
                "and subagent.<kind>{} remain available to spawn child agents " ++
                "that finish with done{}.\n" ++
                "Load help{load=\"workflow\"} or skill{load=\"workflow-authoring\"} " ++
                "for .zon authoring.\n",
        },
        .git => .{
            .topic = .git,
            .title = "Git with no shell (git{args={...}, dir?})",
            .summary = "The git command line as a list; a report of the worktree.",
            .body =
            \\Command mode, no shell: the git command line as a list, the subcommand first.
            \\  git{"status", "--short"}; git{"diff", "--cached", "--", "src/a.zig"}
            \\  git{"add", "-A"}; git{"commit", "-m", "Fix the parser"}
            \\  git{"mv", "a.zig", "b.zig"}; git{"rm", "old.zig"}; git{"switch", "-c", "feat"}
            \\  -> {ok, exit, text, stdout, stderr, truncated?}
            \\Options, after the list in the same table, or with args={...}:
            \\  git{"log", "--oneline", "-n", "5", dir="sub/repo", expect="any"}
            \\  git{args={"log", "--oneline", "-n", "5"}, dir="sub/repo"}
            \\  - dir = the repository folder (default: the working directory).
            \\  - A failed git stops the script. expect="any" returns it as
            \\    {ok=false, exit, text}, and the script goes on.
            \\Report mode (named keys only, no list) -> same {ok, exit, text, stdout, stderr, ...} table:
            \\  git{}: branch, status, log and diff stat of the worktree.
            \\  git{staged=true, hunks=true}: staged=true reports the index; hunks=true adds the patches.
            \\  git{base?, range?="A..B", paths?={...}, log?=5}: report against base or range.
            \\  git{rev="HEAD"}; git{show="REV:PATH"}
            \\Gotchas:
            \\  - Do not wrap git in try(...): use expect="any".
            \\  - pcall(git, {"push"}) takes a policy refusal; git has no verb methods.
            \\  - Never shell out to git in run{}.
            \\Recipes:
            \\  git{"add", "-A"}; local c = git{"commit", "-m", "Add the test"}
            \\  return { commit = c }
            \\
            \\  local m = git{"merge", "--ff-only", "feat", expect="any"}
            \\  if m.ok == false then return { failed = m.text, exit = m.exit } end
            \\  return { report = git{staged=true, hunks=true} }
            \\
            ,
        },
        .expect => .{
            .topic = .expect,
            .title = "Error handling & mutation guards (expect, try, dry)",
            .summary = "expect=\"ok\"|\"any\"|\"fail\", try(expr), the stop rule, " ++
                "and edit expect=N.",
            .body =
            \\3 forms. Select the form by the tool.
            \\1. expect= on run, git, check and tests (also read, grep, http and mcp.*):
            \\   - expect="ok" (default). run/check/tests: a failed call (ok=false) still returns
            \\     its result. The script stops before the next effect (an edit, a write, a
            \\     command) unless it read r.ok, r.exit or r.tail of that result first. A failed
            \\     git stops the script at once.
            \\   - expect="any": a failure is a normal result (ok=false; run and git keep exit and
            \\     text, run also tail and ms). Nothing stops. Use it for independent checks in 1
            \\     script.
            \\   - expect="fail": a success is the error. No other word is valid.
            \\   - always=true: the call also does not short-circuit in a sequence.
            \\   - run{} with no timeout that still runs after 45 s returns ok=false, exit=-1,
            \\     state="running": not a pass. The pass test is r.exit == 0, or pass timeout=N.
            \\   - check{} has no .exit field: read r.ok. tests{} has .exit.
            \\2. try(expr) on a read, a grep, a query, a helper or a fan-out:
            \\   - It takes exactly 1 expression: try(read{path="a"}) or try(f(x)).
            \\     try(f, x) throws.
            \\   - Success: the value of the expression. A tool result table that has no ok field
            \\     gets ok=true. A list, a string or a number comes back unchanged.
            \\   - Failure: {ok=false, text, error, rows={}, items={}, lines={}}. text and error
            \\     hold the whole error message with its "Next step:" hints.
            \\   - Test r.ok == false, never `not r.ok`: only a plain list has ok == nil, so
            \\     `not r.ok` is also true for a success. .ok on a string or a number throws
            \\     ("text has no field 'ok'").
            \\   - flat_map reads a failure table as its empty rows: a failed item adds nothing.
            \\   - Reads inside try(...) and inside a `return { ... }` table still run in
            \\     parallel.
            \\   - try does not catch an engine limit or a host stop.
            \\   - A try(...) call as the last statement prints nothing: return its result.
            \\   - Do not wrap run, git, check or tests in try: a failed run inside try loses
            \\     exit, tail and ms, and a failed check or tests call does not throw.
            \\   - pcall(f, x) -> ok, value is the plain Lua form for a function with its
            \\     arguments; it also takes a refusal.
            \\   - retry{attempts=N, fn=function(attempt) ... end, delay_ms?=0}: retries throws or
            \\     ok == false tables up to N (1..10) times (delay_ms 0..5000). Composes with try()
            \\     and :or_else(fallback|fn).
            \\3. edit{path|glob|qid, steps={...}, expect=N}: the bulk edit writes ONLY when the
            \\   total number of changes equals N. With another total, it throws and writes no
            \\   file. dry=true shows the changes and writes nothing (also on workflow.cleanup).
            \\Recipes:
            \\  local a = run{cmd={"zig", "build", "check"}, timeout=300, expect="any"}
            \\  local b = check{expect="any"}
            \\  return { build = a, check = b, pass = (a.exit == 0 and b.ok) }
            \\
            \\  return { a = try(read{path="src/a.zig"}), b = try(read{path="src/b.zig"}) }
            \\
            \\  local m = map(paths, function(p) return {path=p, res=try(read{path=p})} end)
            \\  return { lines = flat_map(m, "res"),
            \\    failed = map(filter(m, function(x) return x.res.ok == false end),
            \\      function(x) return {path=x.path, why=x.res.text} end) }
            \\
            \\  return { preview = edit{glob="src/**/*.zig", steps={{find="old", with="new"}},
            \\    expect=3, dry=true} }
            \\
            ,
        },
        .lessons => .{
            .topic = .lessons,
            .title = "Project lessons, decisions & backlog (lessons{}, backlog{}, request{})",
            .summary = "Query recorded project decisions, postmortems, and session requests.",
            .body =
            \\Signature:
            \\  lessons{about?, file?, symbol?, since?, topic?, limit?=5, id?, full?, items?=false}
            \\  backlog{add?, kind?="task"|"question", id?, done?, blocked?}
            \\  request{text?, kind?="request"|"constraint"|"question"|"task", id?,
            \\    state?="open"|"approved"|"rejected"|"done"|"blocked"|"queued"|"in_lane"|"dropped",
            \\    run?, rank?, done?, blocked?, decision?}
            \\Limits & defaults:
            \\  - lessons limit: default 5, max 20; pass id=N, full=true for the full file.
            \\  - Check recorded decisions before picking defaults, backends, or wording.
            \\  - Rows: db{from="lessons"|"backlog"}:where{state="open"}.
            \\Recipe:
            \\  return { lessons = lessons{about="http", limit=5} }
            ,
        },
        .data => .{
            .topic = .data,
            .title = "Data helpers & strict schemas (filter, map, flat_map, pick, count_by, ...)",
            .summary = "Each helper with its result, `:` chains, strict pick(), " ++
                "default query columns.",
            .body =
            \\xs is a list or a tool result. A tool result unwraps to its rows/items/lines; a
            \\string unwraps to its lines. Each helper returns a new value. key_or_fn is a field
            \\name, a nested path "a.b", or function(x, i). Never write a manual loop for these
            \\jobs.
            \\Signatures:
            \\  where(xs|str, pred) -> Collection|list (alias: filter)
            \\    pred: {field=value} exact | {field={op=value}} | function(x, i) -> boolean |
            \\      a bare {op=value} on a string or a list of strings
            \\    op: contains|not_contains|icontains|not_icontains|prefix|starts_with|not_prefix|
            \\      not_starts_with|suffix|ends_with|not_suffix|not_ends_with|match|ne|lt|le|lte|gt|ge|gte|between|null|one_of|not_in
            \\      (match is a regex; string ops accept str or list; unknown op throws)
            \\    1 value of a list: {field={["in"]={"a","b"}}} or one_of/any_of={"a","b"}
            \\    strings: r.text:where{match="fail|warn"} | names:where{contains="TODO"}
            \\  reject(xs|str, pred) -> Collection|list (inverse of where)
            \\  select(xs, {"col1","col2"}) -> Collection|list (projects columns; pushes down on files/symbols/db)
            \\  first(xs, pred?) -> 1 item | nil
            \\  last(xs, pred?) -> 1 item | nil | min_by(xs, k_or_fn) -> item|nil | max_by(xs, k_or_fn) -> item|nil
            \\  any(xs, pred?) -> bool | every(xs, pred) -> bool | none(xs, pred?) -> bool (short-circuit)
            \\  where_any(xs, {pred1, pred2, ...}) -> list (OR across #ref:where predicate tables, null-safe)
            \\  extend(xs|row, {col=val|fn, ...}|fn) -> list|row (immutable shallow copy adding/updating cols)
            \\  map(xs, key_or_fn) -> list (a nil result is left out)
            \\  flat_map(xs, key_or_fn?) -> list: each inner list is spliced in; nil, {} and a
            \\    try(...) failure table add nothing
            \\  each(xs, fn) -> xs: runs fn(item, i) for side effects and returns the receiver
            \\  reduce(xs, init, fn) | reduce(xs, fn, init) -> acc: folds acc = fn(acc, item, i)
            \\    across items (mutate & return acc for O(N); empty/nil -> init)
            \\  partition(xs, pred?) -> {ok=list, err=list}: without pred, splits try(...) failure tables
            \\    (item.ok == false) into err and rest into ok; with pred, splits matches into ok and
            \\    non-matches into err
            \\  or_else(val, fallback|fn) -> val|fallback: returns val unless nil, json.null, or
            \\    val.ok == false; works as v:or_else(fb) on any value including nil/primitives
            \\  pick(xs, {"name","line"}, max?) -> list+receipt ({[1..n], items, total, text}):
            \\    p[1].name and p.items[1].name both work; chains with any helper.
            \\    STRICT: a field that no row has throws and names the valid fields (the known
            \\    AST/grep/file fields path, line, lines, bytes, kind, ... do not throw).
            \\    An empty list does not throw: it gives items={} and total=0.
            \\    On unknown rows, check keys(xs[1]) or db{from=..., schema=true} first, or use
            \\    map(xs, fn) for optional fields.
            \\  sort_by(xs, key_or_fn?, "asc"|"desc"?) -> list (default "asc"; leading "-" on string
            \\    key is desc even with 2nd arg; nil keys sort last; stable)
            \\  take(xs, n) -> the first n | take(xs, -n) -> the last n |
            \\    take(xs, n, offset) -> n items from item offset (1-based)
            \\  drop(xs, n) -> skip first n (negative drops last |n|) | reverse(xs) -> reversed list
            \\  compact(xs) -> drop nil/json.null/""/try-fail | chunk(xs, n) -> batches | zip(xs, ys) -> {{a,b}}
            \\  pipe(x, fn, ...) -> fn(x, ...) inline in a `:` chain
            \\  join_by(xs, ys, lk, rk?) | left_join(xs, ys, lk, rk?) | semi_join(xs, ys, lk?, rk?) | anti_join(xs, ys, lk?, rk?)
            \\    -> O(N+M) hash joins (semi_join/anti_join also work on scalar lists; rk defaults to lk)
            \\  slice(read|list|str, first, last?) -> 1-based inclusive lines joined by "\n"
            \\    (respects read{}.first; clamps to bounds; disjoint range -> "")
            \\  count(xs, pred?) -> number | count(str|result, pat, plain?) -> matches
            \\  count_by(xs, key_or_fn?, top?) -> list of {key, count}, desc
            \\  top(xs, key_or_fn?, n?=15) | top(xs, n?=15) -> list of {key, count}, desc (alias count_by)
            \\  contains(xs|str, val) -> boolean (list: exact element; string: substring)
            \\  agg(xs, group?, {col="count"|"count_if(expr)"|"count_distinct(f)"|"sum(f)"|"avg(f)"|"min(f)"|"max(f)"|"first(f)"|"collect(f)"|"collect_distinct(f)"}, order?)
            \\    -> list of grouped rows (uniform across files/symbols/grep/db/lists; group: "col"|{"c1","c2"}|fn|{alias=fn}; ungrouped :agg(spec) -> 1-row list; count_if supports ==/!=/</<=/>/>=, :starts_with/:ends_with/:contains, and `and`/`or`; optional order="-col")
            \\  enumerate(xs|read|str, start?) -> list of {index, value} (1-based, or starting at read{}.first)
            \\  union(a, b, ...) -> flat spliced list (auto-unwraps tool results, skips nil/{}/try-fail)
            \\  group_by(xs, key_or_fn) -> {[key]=list} (chain with :entries() -> {{key,value}})
            \\  index_by(xs, key_or_fn, val_or_fn?) -> {[key]=item|val} (the last item wins)
            \\  uniq(xs, key_or_fn?) -> list: the first item of each key, in input order (an item
            \\    with a nil key is left out)
            \\  sum(xs, key_or_fn?) -> number (empty -> 0)
            \\  stats(xs, key_or_fn?) -> {count, sum, min?, max?, avg?} (an empty list gives only
            \\    count=0 and sum=0)
            \\  keys(tbl) -> sorted list of the keys | values(tbl) -> list | entries(tbl) -> {{key,value}}
            \\  split(s, sep?="\n") -> list (sep is literal text) | join(xs, sep?="\n") -> string
            \\  re.find_all(s, regex) -> list of matches (str/cap1; caps[] if >=2 groups)
            \\Chaining with `:` (the free-function form also works; names:map(f) equals
            \\map(names, f)):
            \\  - Each list, tool result (read, grep, files, symbols, db, pick) and string takes the helpers as
            \\    methods. Only `:` finds a helper: a plain d.map is nil.
            \\  - Non-function fields like r.count or r.next never block `:count()` or `:next()`.
            \\  - A string takes filter, map, flat_map, take, slice, count and split.
            \\  - Result pipes: r:next(), r:all(max_pages?=32), r:read(opts?), r:edit(opts),
            \\    r:rename(new_name, opts?), e:check().
            \\  - group_by, index_by and stats return a keyed table; chain :entries() to iterate.
            \\Default files{}/db{from=...} columns (select={...} REPLACES them; name each column that
            \\you read):
            \\  - files: path, mtime, lang, bytes, lines, ext (a dir row has no lines and no
            \\    bytes); kind and depth are present only with depth=
            \\  - lessons: id, title, topic (pass select={"id","title","topic","fix"} for fix)
            \\  - backlog: id, kind, state, run, text, decision, updated
            \\  - reports: run, status, summary, ... | runs: created, id, name, plan, state, step
            \\Recipes:
            \\  return grep{pattern="DIRECT_", path="src"}:filter({path={contains="codemode"}})
            \\    :pick({"path","line","text"}):sort_by("line","desc"):take(10)
            \\
            \\  return try(files{path="src"}):sort_by("lines", "desc"):take(10)
            \\
            \\  return files{path="src", glob="**/*.zig"}:sum("bytes")
            \\
            \\  return db{from="runs"}:where{state="failed"}:take(20):first()
            \\
            \\  return symbols{path="src/lua"}:filter({kind="fn"}):index_by("name")
            \\
            \\  local errs = read{path="build.log"}.text:filter({match="error:|warning:"}):uniq()
            \\  return { total = errs:count(), sample = errs:take(20) }
            \\
            \\  -- Nested JSONL + count
            \\  local xs = read{path="trace.jsonl", jsonl=true}:filter({role="assistant"})
            \\    :flat_map("content"):filter({type="toolCall"})
            \\    :map(function(x, i)
            \\      return {n=i, lines=count(x.code, "\n", true)+1, bytes=#x.code}
            \\    end)
            \\  return { calls = xs, bytes = xs:stats("bytes") }
            \\
            \\  -- Fan-out: a failed item adds nothing
            \\  return paths:flat_map(function(p) return try(grep{pattern="TODO", path=p}) end)
            \\    :count_by("path", 15)
            \\
            \\  -- Batch runs: timeout=N makes no background job, so r.exit == 0 is the pass test
            \\  return names:map(function(n)
            \\    local r = run{cmd={"zig", "build", "test_server_unit", "-Dfixtures=false",
            \\      "-Dfilter=" .. n}, timeout=300, expect="any"}
            \\    return {filter=n, ok=(r.exit==0), exit=r.exit,
            \\      summary=r.text:filter({match="passed|failed|FAIL"}):take(-3):join(" / ")}
            \\  end)
            \\
            \\  -- Free-function form
            \\  local r = read{path="log.jsonl", jsonl=true}
            \\  return { cols = keys(r.rows[1]), top = count_by(r, "kind", 15),
            \\    last = take(r, -5) }
            \\
            \\Functional algorithms (zero for/while loops):
            \\  -- Stateful line parser / section collector (:reduce; always return acc)
            \\  local st = ls:reduce({ cur = nil, defs = {} }, function(s, line)
            \\    local name = re.match(line, [=r[const\s+([A-Z0-9_]+)\s*=]=r])
            \\    if name then s.cur = name; s.defs[name] = {} end
            \\    if s.cur then s.defs[s.cur][#s.defs[s.cur] + 1] = line end
            \\    return s
            \\  end)
            \\
            \\  -- Token lookahead/skip/abort in :reduce (or match compound calls in re.find_all)
            \\  local st = toks:reduce({ out = {}, skip = 0, bad = false }, function(s, t, i)
            \\    if s.bad then return s end
            \\    if s.skip > 0 then s.skip = s.skip - 1; return s end
            \\    if t.fn and toks[i + 1] then s.out[#s.out + 1] = toks[i + 1].arg; s.skip = 1
            \\    elseif t.val then s.out[#s.out + 1] = t.val else s.bad = true end
            \\    return s
            \\  end)
            \\
            \\  -- Merge overlapping {a, b} ranges or collapse consecutive runs
            \\  local merged = ranges:sort_by("a"):reduce({}, function(acc, r)
            \\    local last = acc[#acc]
            \\    if last and r.a <= last.b then last.b = math.max(last.b, r.b)
            \\    else acc[#acc + 1] = { a = r.a, b = r.b } end
            \\    return acc
            \\  end)
            \\
            \\  -- Pairwise deltas / sliding window (no `for i = 1, #xs - 1`) & chunked batches
            \\  local gaps = nums:zip(nums:drop(1)):map(function(p) return p[2] - p[1] end)
            \\  local chunks = paths:chunk(10):map(function(b) return read{path = b} end)
            \\
            \\  -- Dict transform (no `pairs`), inline full-scope anti_join (never local RHS), and pipe
            \\  local top_kv = tbl:entries():where{value = {gt = 0}}:sort_by("-value"):take(10)
            \\  return { unused = symbols{kind = "defs", path = p}:where{enclosing = "", kind = {ne = "test"}}
            \\    :anti_join(symbols{kind = "refs", path = "src"}:where{kind = {ne = "definition"}}, "name") }
            \\  local out = rows:where{ok = true}:pipe(normalize):pipe(summarize, 5)
            \\
            \\  -- Filter by target defs (captures re-exports/methods/builders), agg, & enrich in 1 call
            \\  return { top = symbols{kind = "calls", path = "src"}:where{test_block = false}
            \\    :semi_join(symbols{kind = "defs", path = "src/mod"}:where{kind = "fn"}, "leaf", "name")
            \\    :agg({"resolved_callee", "leaf"}, {calls = "count", files = "count_distinct(path)"}, "-calls")
            \\    :take(20)
            \\    :left_join(symbols{kind = "defs", path = "src/mod"}:where{kind = "fn"}:agg("name", {def_path = "first(path)"}), "leaf", "name") }
            \\
            \\  -- Case-insensitive multi-term matrix across files & indexed line filtering (0 loops)
            \\  local by_term = grep{path = {a, b}, pattern = terms, regex = false, icase = true, extract = true}
            \\    :agg(function(r) return r.match:lower() end, {lines = "collect_distinct(line)", files = "collect_distinct(path)"})
            \\  local direct = read{path = a}:enumerate():where{index = {ge = 482}, value = {icontains = "need"}}
            \\
            ,
        },
        .waits => .{
            .topic = .waits,
            .title = "Waits, background jobs & probes " ++
                "(wait, wait_for, run{job}, db{from=\"procs\"}, stat)",
            .summary = "Exact signatures, return fields, and progress rules for waits and jobs.",
            .body =
            \\Rule: never poll. The end of a child comes as pushed mail. Do your own work, and
            \\call a wait only when no work is left. Do not call a wait or workflow.status in a
            \\loop.
            \\Signatures & return fields (strict -- unknown args or fields throw):
            \\  - local m = wait{mail=true, seconds?=30} -> {woke, text, why?, outcome?}:
            \\    always a table; m.woke is true when mail arrived, false on timeout. Max 120 s.
            \\    wait{seconds=N} is the same call.
            \\  - workflow.wait{ids={"r1","r2"}, mail?=false, seconds?=30} ->
            \\      {[id]={id, state, phase?, reason?, report?, verdict?, text},
            \\       notice?, woke_by?, mail?}
            \\    It returns as soon as ANY listed run ends, or after seconds (max 120); to
            \\    wait for multiple runs, inspect which IDs are still live and call
            \\    workflow.wait again on the remaining IDs. w[id].text is the printable
            \\    status; w[id].report is there after the end of that run. mail=true also
            \\    returns on mail; woke_by is "mail"|"run"|"timeout".
            \\  - run{cmd, background=true} -> {ok=false, exit=-1, state="running", job=J, text},
            \\    at once (does not abort script).
            \\    Without timeout, >45 s becomes a background job: ok=false, exit=-1,
            \\    state="running", job=J (does not abort script); pass timeout=N (<=3600s)
            \\    for no job (timeout -> state="timed_out", ok=false).
            \\  - Manage jobs: run{job=J, wait?=seconds|true, kill?} -> {state, exit?, tail, text}
            \\    (state is "running"|"ended"|"timeout"|"cancelled"; exit is there after the end).
            \\  - wait_for{job="b1", seconds?=120, every?=2, match?, regex?, fail?,
            \\      progress?, idle_seconds?, max_seconds?} ->
            \\      {found, reason, seconds, line?, tail, text, job?, producer_state?, exit?}
            \\  - wait_for{path="build.log", match="text", seconds?=120}: the same result, for a
            \\    log file.
            \\    NOTE: max_seconds and positive idle_seconds REQUIRE progress="<regex (\d+)>"!
            \\    Without progress, pass only seconds=N (max 120), and wait again when
            \\    reason == "timeout".
            \\  - db{from="procs", where?, select?, order?, limit?} ->
            \\      {rows={{pid, ppid, pgid, state, etime, name, cmd, job?, owned, rss_kb}},
            \\       count, more, qid, text}
            \\  - stat{path} -> {path, exists, kind?, size?, is_file, is_dir, mtime_ns?, text}
            \\  - disk_free{path?} -> {path, free_bytes, total_bytes, text}
            \\Recipes:
            \\  local j = run{cmd="zig build test", background=true, expect="any"}
            \\  local w = wait_for{job=j.job, seconds=120}
            \\  return { found = w.found, reason = w.reason, exit = w.exit, tail = w.tail }
            \\
            \\  local w = workflow.wait{ids={a.run, b.run}, seconds=120}
            \\  return { a = w[a.run].state, b = w[b.run].state, woke_by = w.woke_by }
            \\
            \\  local m = wait{mail=true, seconds=60}
            \\  return { woke = m.woke, text = m.text }
            \\
            ,
        },
        .plan => .{
            .topic = .plan,
            .title = "Live plan checklist (plan{})",
            .summary = "All plan{} actions (create, step, entry, decide, show, list, drop, continuation).",
            .body =
            \\plan{action?="create"|"step"|"entry"|"decide"|"show"|"list"|"drop"|"continuation",
            \\     title?, summary?, steps?, step?, state?, brief?, accept?, checks?, notes?,
            \\     plan?, id?} -> {plan?, id?, text}
            \\  - Keeps 1 live plan per multi-step delivery (<=8 steps) in planner.db; survives folds.
            \\  - Without action=: title or steps creates a plan; step=N updates a step.
            \\  - plan=N (alias id=N) selects a plan other than the open one.
            \\Actions:
            \\  - create: local pl = plan{title="...", summary?="...", steps={...}} -> {plan, id, text}
            \\    Step 1 starts active (do not re-activate it).
            \\
            ++ "    " ++ prompts.PLAN_STEP_FORM ++
                " (never description/acceptance/check/verify).\n" ++
                \\  - update: plan{step=N, state?="todo"|"active"|"done"|"skipped"|"blocked",
                \\    brief?="...", accept?={...}, notes?="...",
                \\    checks?={{n=1, pass=true, note?="..."}}}
                \\    (brief replaces step text; never pass summary or title on an update).
                \\  - add step: plan{action="step", title="...", summary?="..."} appends a todo step
                \\    (never combine title with state, brief, notes, or checks).
                \\  - read: plan{action="show", step?} | plan{action="list"}.
                \\  - record:
                \\    plan{action="entry", step=N, kind="task"|"report"|"review"|"fix", text="...",
                \\         verdict?="approve"|"changes"} (kind="review" requires verdict)
                \\    plan{action="decide", what="...", why="...",
                \\         evidence="sha, file:line, or URL", result?="..."}
                \\  - end: plan{action="drop", plan?} ends an unfinished plan.
                \\    action="continuation" is ONLY for an explicit user request.
                \\Recipes:
                \\  local pl = plan{
                \\    title = "Fix auth timeout",
                \\    steps = {
                \\      {title = "Inspect client retry loop", accept = {"Root cause identified"}},
                \\      {title = "Patch retry and add test", accept = {"tests pass"}, needs = {1}},
                \\    },
                \\  }
                \\  return { plan = pl }
                \\
                \\  plan{step=1, state="done", checks={{n=1, pass=true, note="Found deadline"}}}
                \\  return { next = plan{step=2, state="active"} }
            ,
        },
        .regex => .{
            .topic = .regex,
            .title = "Regex (re.*) vs Lua % patterns",
            .summary = "RE2-like regex (+ lookaround, Unicode \\p{...}, named groups, POSIX, hex), re.*, and Lua % patterns.",
            .body =
            \\Regex (linear-time RE2 + extensions; unanchored search; write in [=r[...]=r]):
            \\  Used by: grep{}, symbols{match=...}, :where{col={match=...}}, edit{regex=true}, and re.*.
            \\  Syntax: \d \D \w \W \s \S \b \B (ASCII; . = 1 UTF-8 cp, or 1 byte in b mode; in re.* . matches \n by default -- use (?-s) or [^\n], grep{} defaults . != \n) \A \z \xHH \u{H+} [[:alpha:]]..[[:xdigit:]] [[:^...:]]
            \\    \p{...} \P{...} \pL \PL (also inside [...]/[^...]; no [a&&b], use lookahead e.g. (?=\P{ASCII})\p{L}):
            \\    cats L/Lu/Ll/Lt/Lm/Lo/LC/N/Nd/Nl/No/P/S/Z/M/C, props White_Space/Hex_Digit/ASCII_Hex_Digit/ASCII/Any,
            \\    scripts Latin/Greek/Cyrillic/Arabic/Hebrew/Devanagari/Han/Hiragana/Katakana/Hangul/Common/Inherited (optional gc=/sc=/Script=).
            \\    (?:...) (?<name>...) (?P<name>...) (?i:...) (?-i:...) (?=...) (?!...) (?<=...) (?<!...) (variable-length lookbehind OK)
            \\    *? +? ?? {n,m} {n,m}?; # is literal unless x flag (in x, whitespace & # comments ignored outside [...]; escape \ / \#).
            \\  Flags: (?i)(?m)(?s)(?x) inline (group-scoped; (?-i) resets) or (?i:...); leading (?b)=byte mode; re.* also takes flags="imsxb" (grep/edit use inline flags).
            \\  Unsupported (throws): backrefs (\1..\9); max 32 capture groups (named groups count).
            \\re.* functions:
            \\  - re.find(s, pat, init?, flags?) -> start, end, caps... | nil (1-based inclusive byte offsets; unanchored; ^ anchors to string start)
            \\  - re.match(s, pat, init?, flags?) -> match | caps... | nil (unanchored search; multiple returns, NOT a table; ^ anchors to string start)
            \\  - re.find_all(s, pat, flags?) -> list (always {}, never nil; 0 groups: match str; 1 unnamed: cap1 str; >=2 or named: table {[1..N], <name>=...}, unmatched group is nil)
            \\  - re.gsub(s, pat, repl, n?, flags?) -> str, count (2 values: wrap (re.gsub(...)) in tables; repl: %0-%9/%% str, table, or fn [tbl/fn gets cap1.. or full match if 0 groups; nil keeps match]; edit{regex=true} uses $1..$9/$$)
            \\  - re.gmatch(s, pat, flags?) -> iterator
            \\Lua % patterns (NOT regex):
            \\  Used by: string.find/match/gmatch/gsub and count(str, pat).
            \\  Literal search: s:find("x", 1, true), count(s, "\n", true), s:replace(old, new).
            \\Recipes:
            \\  local ids = re.find_all(r.text, [=r[yw_([0-9a-f]+)]=r])
            \\  local cleaned = re.gsub(line, [=r[(?i)\b(warn|error):\s*]=r], "")
            \\  return { ids = ids:uniq(), cleaned = cleaned }
            \\Extract/parse code blocks (no char loops; prefer symbols{} + ls:take(...) over (?m)):
            \\  -- Guard >800 lines / >48 KiB (no io.open):
            \\  local r = read{path = p}
            \\  local ls = r.last < r.total
            \\    and git{"show", "HEAD:" .. p}.stdout:split("\n") or r.lines
            \\  return symbols{path = p, kind = "defs"}:map(function(d)
            \\    local body = ls:take(d.end_line - d.line + 1, d.line):join("\n")
            \\    -- Strip comments (use (?m)^\s*//[^\n]* when strings hold URLs):
            \\    local clean = re.gsub(body, [=r[//[^\n]*]=r], "")
            \\    local vals = re.find_all(clean, [=r["(?:\\.|[^"\\])*"]=r]):map(function(s)
            \\      return try(json.decode(s)):or_else(s)
            \\    end)
            \\    return { name = d.name, vals = vals }
            \\  end)
            \\
            \\Single-pass tokenizer & unescaper (replaces while/pos/sub char scanners):
            \\  -- Named alternation extracts all token kinds in order; re.gsub unescapes in 1 call
            \\  local esc = { n = "\n", t = "\t", r = "\r", ['"'] = '"', ['\\'] = '\\' }
            \\  local parts = re.find_all(rhs,
            \\    [=r["(?<str>(?:\\.|[^"\\])*)"|\b(?<ref>[A-Z][A-Z0-9_]{2,})\b]=r]):map(function(m)
            \\    if m.str then
            \\      return { kind = "str",
            \\        val = (re.gsub(m.str, [=r[\\(.)]=r], function(c) return esc[c] or c end)) }
            \\    end
            \\    return { kind = "ref", val = m.ref }
            \\  end)
            \\  -- Chain :reduce(init, fn) on parts to fold/evaluate/accumulate into state
            ,
        },
        .fs => .{
            .topic = .fs,
            .title = "Filesystem ops, utilities & archives " ++
                "(mv/cp/mkdir/rm/chmod/ln/touch/du/sha256/which/diff/tar/unzip)",
            .summary = "Cross-platform Zig stdlib file/dir ops, disk usage, SHA-256, " ++
                "PATH lookup, unified file diff, tar/zip archives, stat, and disk_free " ++
                "under policy/sandbox (no shell).",
            .body =
            \\Signatures (argv strings/ints, args={...}, or named keys;
            \\  opts: dir?, dry?, expect?="ok"|"any"|"fail"):
            \\  mv{"src", "dst"} | mv{src=, dst=, force?, no_clobber?, dir?, dry?, expect?}
            \\  cp{"-r", "src", "dst"} | cp{src=, dst=, recursive?, archive?, force?,
            \\    no_clobber?, ...}
            \\  mkdir{"-p", "a/b"} | mkdir{path|paths=, parents?, dir?, dry?, expect?}
            \\  rm{"-rf", "path"} | rm{path|paths=, recursive?, force?, dir?, dry?, expect?}
            \\  chmod{"+x", "script.sh"} | chmod{"-R", "0755", "dir"} |
            \\    chmod{mode="+x", path|paths=, recursive?} (octal "0755" or symbolic; -R)
            \\  ln{"-s", "target", "link"} | ln{target=, link=, symbolic=true, force?}
            \\    (symlink target is relative to link's directory)
            \\  touch{"a", "b"} | touch{"-c", "a"} | touch{path|paths=, no_create?}
            \\    (create empty or update mtime without truncating)
            \\  du{"-s", ".zig-cache"} | du{"-d", 1, "--exclude", ".git", "."} |
            \\    du{path|paths=, depth?, summarize?, human?, all?, exclude?}
            \\  sha256{"f1", "f2"} | sha256{"-c", "sums.txt"} | sha256{text="...", check?} |
            \\    sha256{path|paths=, check?="<64-hex>"|bool|path}
            \\  which{"zig", "rg", "git"} | which{"-a", "zig"} | which{cmd|cmds=, all?, dir?}
            \\  diff{"-u", "a.txt", "b.txt"} | diff{"-U", 1, "-w", "a", "b"} |
            \\    diff{a|a_text=, b|b_text|text=, context?, brief?, ignore_space?,
            \\    ignore_all_space?, ignore_case?}
            \\  tar{"-tzf", "a.tgz"} | tar{"-xf", "a.tgz", "-C", "out", "sub/"} |
            \\    tar{"-czf", "out.tgz", "."} | tar{file=, list|extract|create=, path|paths?,
            \\    dest?, strip?, gzip?, keep_old?} (auto-gzip on .tgz/.tar.gz; dest=-C)
            \\  unzip{"-l"|"-v"|"--list", "a.zip"} | unzip{"a.zip", "-d", "out", "src/*"} |
            \\    unzip{file=, list?, extract?, dest?, overwrite?, never_overwrite?, quiet?,
            \\    path|paths?}
            \\  stat{path} -> {path, exists, kind?="file"|"dir"|"symlink"|"other", size?, mtime?, text}
            \\  disk_free{path?} -> {path, free_bytes, total_bytes, text}
            \\Return shapes (string ops / .. on .text; utilities/archives auto-unwrap .entries
            \\  for :where/:map/:sort_by/:take):
            \\  mv/cp/mkdir/rm/chmod/ln/touch: {ok, op, paths, count, dry, text, error?}
            \\    (chain Collection ops on r.paths)
            \\  du: {ok, op, total_bytes, human, entries={{path, bytes, files, dirs, depth,
            \\    is_dir, human}}, count, truncated, text}
            \\  sha256: {ok, op, mode?, hash?, hashes?, entries={{path, hash?, expected?,
            \\    bytes?, ok?}}, count, failed?, error?, text}
            \\  which: {ok, found, op, path?, paths, entries={{name, found, path?, paths}},
            \\    count, error?, text}
            \\  diff: {ok, op, changed, equal, binary, added, removed, patch, text}
            \\  tar: {ok, op, mode="list"|"extract"|"create", gzip?, entries?={{path, kind,
            \\    size, mode, link_name?}}, count, total_bytes?, dry, text}
            \\  unzip: {ok, op, mode="list"|"extract", entries={{path, kind, size,
            \\    compressed_size, is_dir}}, count, total_bytes, dry, text}
            \\Error semantics & safety:
            \\  - Verdicts stay in fields without throwing: which (ok=false, found=false,
            \\    error="not found: ..."), diff (ok=true, changed=true), sha256 -c
            \\    (ok=false, failed=N, error="..."). Only bad usage, IO, or policy throws.
            \\  - Cross-platform (Linux/macOS/Windows) via Zig stdlib; never spawns a shell.
            \\  - Every path, recursive descendant, and archive entry is checked against
            \\    sandbox and PolicyGate (.write required for tar -x/-c & unzip extract).
            \\  - tar{} and unzip{} block path traversal (.., absolute/drive paths, escaping
            \\    symlinks) and cap entries/bytes; extra operands filter entries.
            \\  - dry=true previews mutations without touching disk; expect="any" catches
            \\    operational IO errors as {ok=false, error=...}.
            \\Recipes:
            \\  write{path="scripts/run.sh", content="#!/bin/sh\necho hi\n"}
            \\  chmod{mode="+x", path="scripts/run.sh"}
            \\  local big = du{"-d", 1, "--exclude", ".git", "."}:where{bytes={gt=1024}}:take(5)
            \\  local d = diff{a_text=old_s, b_text=new_s, context=2}
            \\  local z = tar{"-czf", "dist.tar.gz", "src"}
            \\  return { big = big, changed = d.changed, archive = z.text }
            ,
        },
    };
}

test "topics: every enum variant parses canonically and has non-empty card" {
    const testing = std.testing;
    for (ALL) |t| {
        try testing.expectEqual(@as(?Topic, t), parse(t.name()));
        const c = card(t);
        try testing.expectEqual(t, c.topic);
        try testing.expect(c.title.len > 0);
        try testing.expect(c.summary.len > 0);
        try testing.expect(c.body.len > 0);
    }
    try testing.expectEqual(@as(?Topic, .http), parse("HTTPS"));
    try testing.expectEqual(@as(?Topic, .db), parse("sqlite"));
    try testing.expectEqual(@as(?Topic, .db_session), for_db("session"));
    try testing.expectEqual(@as(?Topic, .db_session), for_db("s_1234"));
    try testing.expectEqual(@as(?Topic, .db_session), for_db("yw_abcd"));
    try testing.expectEqual(@as(?Topic, .db_project), for_db("project.db"));
    try testing.expectEqual(@as(?Topic, .db_planner), for_db("planner"));
    try testing.expectEqual(@as(?Topic, .db_ymir), for_db("ymir"));
    try testing.expectEqual(@as(?Topic, .db), for_db("external/app.db"));
    try testing.expectEqual(@as(?Topic, null), parse("nonexistent"));
}

test "topics: every bundled workflow is in the prompts and in the workflow help" {
    const testing = std.testing;
    const bundled = @import("../workflow/bundled.zig");
    const help = @import("../codemode/help.zig");
    const signature = help.SIGNATURES.get("workflow.start") orelse return error.SignatureMissing;
    const workflow_body = card(.workflow).body;
    var names = std.mem.splitSequence(u8, prompts.BUNDLED_WORKFLOW_NAMES, ", ");
    for (bundled.ENTRIES) |entry| {
        try testing.expectEqualStrings(entry.name, names.next() orelse return error.NameMissing);
        const marker = try std.fmt.allocPrint(testing.allocator, "\n  {s}: ", .{entry.name});
        defer testing.allocator.free(marker);
        try testing.expect(std.mem.find(u8, workflow_body, marker) != null);
        try testing.expect(std.mem.find(u8, signature, marker) != null);
    }
    try testing.expect(names.next() == null);
    try testing.expect(std.mem.find(u8, signature, prompts.NATIVE_ARGS_COMMON) != null);
    const plan = help.SIGNATURES.get("plan") orelse return error.SignatureMissing;
    try testing.expect(std.mem.find(u8, plan, "{title=\"...\" (required)") != null);
    const plan_body = card(.plan).body;
    try testing.expect(std.mem.find(u8, plan_body, prompts.PLAN_STEP_FORM) != null);
    try testing.expect(std.mem.find(
        u8,
        plan_body,
        "never description/acceptance/check/verify",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        plan_body,
        "never pass summary or title on an update",
    ) != null);
    try testing.expect(std.mem.find(u8, plan_body, "action=\"step\"") != null);
    const waits_body = card(.waits).body;
    try testing.expect(std.mem.find(u8, waits_body, "workflow.wait") != null);
    try testing.expect(std.mem.find(u8, waits_body, "workflow.status") != null);
    try testing.expect(std.mem.find(u8, waits_body, "db{from=\"procs\"") != null);
    try testing.expect(std.mem.find(u8, waits_body, "subagent.wait") == null);
    try testing.expect(std.mem.find(u8, waits_body, "subagent.status") == null);
    try testing.expect(std.mem.find(u8, waits_body, "ok=false, exit=-1") != null);
    try testing.expect(std.mem.find(
        u8,
        waits_body,
        "run{job=J, wait?=seconds|true, kill?}",
    ) != null);
    try testing.expect(std.mem.find(u8, card(.expect).body, "ok=true, exit=-1") == null);
    try testing.expect(std.mem.find(u8, card(.expect).body, "ok=false, exit=-1") != null);
}
