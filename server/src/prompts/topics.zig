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
    mcp,
    workflow,
    subagent,
    git,
    expect,
    lessons,
    data,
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
            .db, .expect, .lessons, .data, .waits => null,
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
    "http, db, mcp, workflow, subagent, git, expect, lessons, data, waits";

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
    .{ "mcp", .mcp },
    .{ "workflow", .workflow },
    .{ "workflows", .workflow },
    .{ "subagent", .subagent },
    .{ "subagents", .subagent },
    .{ "agent", .subagent },
    .{ "agents", .subagent },
    .{ "git", .git },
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
            .title = "SQLite read-only queries (query{db=..., schema=true|sql=...})",
            .summary = "SQLite tables and limits, the rare query entities, and transcript{}.",
            .body =
            \\SQLite mode (db= is required; the table names are singular):
            \\  query{db="project"|"planner"|"ymir"|"session"|"<session_or_run_id>"|"path.db",
            \\        schema?=true, sql?, from?, args?, limit?=200, project?, of?}
            \\  -> {columns, rows={{col=val}}, count, more, text}
            \\  - schema=true prints the tables and the columns of that DB (and .ymir/notes.json).
            \\  - sql="SELECT ..." runs 1 read-only SELECT; args={...} fills its ? marks.
            \\  - from="<table>" takes where/select/order/limit as the entity mode does, on 1
            \\    table.
            \\Strict built-in databases & SQL tables (CLOSED WORLD -- ONLY these 4 built-in DBs and
            \\ONLY these listed singular tables exist; NOTHING else exists or is readable in these
            \\DBs; ALWAYS call schema=true before sql= and NEVER guess column names):
            \\  - db="project": event(seq,at,run,kind,text) | kv(key,value) | lesson | mail |
            \\    run(id,parent,name,state,created,ended,data,session) | run_result |
            \\    run_summary | run_test | setting
            \\  - db="planner": criterion | decision | entry | link | plan | plan_seq |
            \\    run_verdict | step (table is "plan", not "planner"/"plans"; use
            \\    query{from="backlog"|"requests"} for backlog/requests)
            \\  - db="ymir": ask_log | kv | model_price | queue | usage_ledger
            \\  - db="session" or "<session_or_run_id>": agent_message(n,at,data,ctx_window) |
            \\    event(seq,type,turn,item,author,at,data) | inbox | item(id,seq,kind,data) |
            \\    meta | policy_event | provider_request | queue | setting (no "transcript" or
            \\    "messages" table; use transcript{})
            \\Session-tree scope & cross-session (of=) -- applies to BOTH SQLite & Entity modes:
            \\  - Scoped to YOUR OWN session tree by default (returns 0 rows in a fresh session
            \\    with no subagents):
            \\    * SQLite: db="project" (run, event, run_result, run_test, run_summary, mail),
            \\      db="planner" (plan, step, criterion, decision, entry, link, run_verdict),
            \\      db="ymir" (queue, ask_log, usage_ledger).
            \\    * Entities: runs, reports, handoffs, plans, steps, requests, events, mail,
            \\      decisions, messages.
            \\  - Unscoped without of=: from="sessions" (machine-wide), from="lessons",
            \\    from="backlog", and db="project" lesson/setting.
            \\  - To read another session's runs/plans/tables, get IDs from query{from="sessions"}
            \\    and pass of="<session_or_run_id>" on either mode (query{from="runs", of=sid} or
            \\    query{db="project", of=sid, sql=...}), or query{db="<session_or_run_id>", sql=...}
            \\    for that session/run's session.db.
            \\  - Guard empty results before indexing (if r.rows[1] then ... or r:first()).
            \\Limits & defaults:
            \\  - limit: default 200, max 2000.
            \\  - Read-only SELECT or PRAGMA table_info only; credential columns are refused.
            \\  - Cells past 4000 bytes are cut: query{from=..., full=true} keeps up to 32768
            \\    bytes per cell (slice=N keeps N, 1..4000); with sql= use
            \\    json_extract(col,'$.k') or substr(col,1,N) before json.decode.
            \\Entity mode (plural names, no db=). Prefer it for Ymir data:
            \\  query{from="<entity>", where?, select?, order?, limit?, of?}
            \\  -> {rows, count, more, qid, text}
            \\  - Hot entities: files, symbols, refs, callers, commits, requests, reports,
            \\    sessions, handoffs, backlog, lessons, runs, plans, steps.
            \\  - Rare entities: events, mail, decisions (Ymir data); imports, calls (code);
            \\    diff, hunks, blame, status, branches, symbol_history (version history);
            \\    json, jsonl, toml, csv, logs (files).
            \\  - symbol_history takes top-level symbol="name" and path, not a where.
            \\  - query{from="<entity>", schema=true} prints the columns of an entity;
            \\    signature("query") gives each argument. An unknown from= throws and names each
            \\    valid entity.
            \\  - query{from="handoffs", where={run="<run id>"}, full=true}: the handoff that a
            \\    run filed with done{}, whole (where: run, status; newest first).
            \\transcript (a function, not a SQL table):
            \\  transcript{id?="session", last?, limit?=50, grep?,
            \\             role?="user"|"assistant"|"toolResult", tool?}
            \\  -> {items={{n,at,role,tool?,is_error,text}}, more, text}
            \\  - id="session" is this session; another id is the session or the run with that id.
            \\  - grep="text" keeps the messages that hold that literal, case-sensitive text.
            \\  - role keeps 1 role; tool keeps the calls of 1 tool.
            \\  - role, tool and grep filter first; last=N then gives the newest N of the matches.
            \\  - item.tool is nil on a message with no tool call (a user message).
            \\Recipes:
            \\  local s = query{db="app.db", schema=true}
            \\  local r = query{db="app.db",
            \\    sql="SELECT id, json_extract(meta,'$.tag') AS tag FROM items LIMIT ?", args={20}}
            \\  return { schema = s, rows = r }
            \\
            \\  local ss = query{from="sessions", order="-updated", limit=5}
            \\  local sid = ss:first() and ss.rows[1].id
            \\  return { runs = sid and query{from="runs", of=sid, order="-created", limit=5} or nil }
            \\
            \\  return { edits = transcript{last=5, role="assistant", tool="edit"} }
            \\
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
            .title = "Durable workflows (workflow.start|run|resume|patch)",
            .summary = "Multi-step or fan-out durable Lua orchestration backed by a journal.",
            .body = "Signature:\n" ++
                "  workflow.start{code|path|name, args?, idempotency_key?} -> {run, text} " ++
                "(main)\n" ++
                "  workflow.run{code|path|name, args?, idempotency_key?} -> {run, text}\n" ++
                "  workflow.resume{ref} -> {run, text}\n" ++
                "  workflow.patch{run, code} -> {run, text}\n" ++
                prompts.HIERARCHY ++
                "Native workflows (name=): what each runs, then its args keys:" ++
                prompts.NATIVE_WORKFLOW_ARGS ++ "\n" ++
                "  args of every native workflow: " ++ prompts.NATIVE_ARGS_COMMON ++ "\n" ++
                "Limits & rules:\n" ++
                "  - Main: use workflow.start or subagent.orchestrator for work with many " ++
                "steps or lanes;\n" ++
                "    use subagent.<verb>{} for 1 slice. A 2nd concurrent raw subagent.code " ++
                "from main is refused.\n" ++
                "  - lane and lane_merge always run an independent reviewer by default.\n" ++
                "  - A wrong args type or value is refused; args has no accept key: name the " ++
                "checks in task.\n" ++
                "  - File path must stay inside the workspace (64 KiB cap).\n" ++
                "  - Completion arrives as pushed mail (no polling; in-script:\n" ++
                "    local m, why = wait{mail=true} -> str | nil, why).\n" ++
                "  - wait{runs={...}} is a call of workflow code only; a codemode script uses\n" ++
                "    subagent.wait{ids={...}} or wait{mail=true}.\n" ++
                "  - workflow.patch keeps the finished steps as they are: change only later " ++
                "steps.\n" ++
                "  - workflow.start is the call of main; workflow.run is the call of an " ++
                "orchestrator. Both return {run, text} at once, and the end of the run " ++
                "comes as mail.\n" ++
                "  - code= is inline workflow Lua. It has subagent.start{}, " ++
                "wait{runs={...}} and the pure data helpers (filter, map, count, sort_by, " ++
                "...).\n" ++
                "  - Replay: after workflow.resume or workflow.patch, the journal gives " ++
                "the result of each finished step, and such a step does not run again. " ++
                "Keep the finished steps identical in the new code.\n" ++
                "Recipes:\n" ++
                "  local w = workflow.start{name=\"lane\", args={task=\"fix src/foo.zig\"}}\n" ++
                "  return { run = w.run, started = w.text }\n" ++
                "\n" ++
                "  local w = workflow.start{code=[=wf[\n" ++
                "    local a = subagent.start{task=args.a, kind=\"code\", " ++
                "query_skip=\"example\"}\n" ++
                "    local b = subagent.start{task=args.b, kind=\"code\", " ++
                "query_skip=\"example\"}\n" ++
                "    local r = wait{runs={a.run, b.run}}\n" ++
                "    return r.runs[1].result .. \"; \" .. r.runs[2].result\n" ++
                "  ]=wf], args={a=\"lane A\", b=\"lane B\"}}\n" ++
                "  return { run = w.run }",
        },
        .subagent => .{
            .topic = .subagent,
            .title = "Subagent lanes (subagent.<verb>{})",
            .summary = "Isolated worktree lanes with query cloning, review/eval, and mail.",
            .body = "Signatures:\n" ++
                "  subagent.code|fix|docs{task, accept={...}, " ++
                "query={{clone=qid}}|query_skip=\"why\"}\n" ++
                "  subagent.investigate|design{task, " ++
                "query={{clone=qid}}|query_skip=\"why\"}\n" ++
                "  subagent.review{of?=run_id, task} | subagent.eval{of=run_id, task}\n" ++
                "  subagent.orchestrator{task|goal, accept?, query|query_skip, name?, model?,\n" ++
                "    effort?=\"low\"|\"medium\"|\"high\"|\"xhigh\"}\n" ++
                "  subagent.fix{issue=\"#42\"|pr=\"#88\", task?, accept?}\n" ++
                "  subagent.review{of=\"<run_id>\", task?}\n" ++
                "  subagent.eval{of=\"<run_id>\", task?, accept?}\n" ++
                "  subagent.handoff{id} (restart=true, text=\"...\" for continuation/rework)\n" ++
                "  subagent.cleanup{ids?|filters?, dry?, expect?, discard?}\n" ++
                "  Manage: subagent.list{state?=\"queued\"|\"running\"|\"sleeping\"|\"done\"|" ++
                "\"failed\"|\"cancelled\"|\"died\"|\"live\"|\"ended\"},\n" ++
                "    .status{id?}, .wait{ids}, .msg{to, text}, .cancel{id}\n" ++
                "Returns: {run, role, text}\n" ++
                prompts.HIERARCHY ++
                "Rules:\n" ++
                "  - Use verb subcalls only (never bare subagent{}).\n" ++
                "  - Main: 1 slice is 1 subagent.<verb>{}; work with many steps or lanes goes " ++
                "to\n" ++
                "    subagent.orchestrator{} or workflow.start{name=\"lane\", args={task=...}}. " ++
                "A 2nd\n" ++
                "    concurrent raw subagent.code from main is refused.\n" ++
                "  - Scout first: run query{}/grep{} first and pass query={{clone=r.qid}} so " ++
                "children\n" ++
                "    start grounded (or name target paths in task).\n" ++
                "  - Never poll children; completions arrive as pushed mail\n" ++
                "    (in-script: local m, why = wait{mail=true} -> str | nil, why).\n" ++
                "  - Waits: subagent.wait{ids={...}} for named runs, wait{mail=true} or bare\n" ++
                "    wait{seconds=N} for mail, wait_for{job=...} for a background run{}.\n" ++
                "Recipe (1 slice):\n" ++
                "  local g = grep{pattern=\"target\", path=\"src\", regex=false}\n" ++
                "  local s = subagent.code{task=\"fix src/foo.zig\", query={{clone=g.qid}},\n" ++
                "    accept={\"zig build check\"}}\n" ++
                "  return { run = s.run, started = s.text }",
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
            \\Report mode (named keys only, no list) -> string, not a table:
            \\  git{}: branch, status, log and diff stat of the worktree.
            \\  git{staged=true, hunks=true}: staged=true reports the index; hunks=true adds the
            \\    patches.
            \\  git{base?, range?="A..B", paths?={...}, log?=5}: the report against a base or
            \\    for a range, for the named paths, with N log lines.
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
            \\   - run{} with no timeout that still runs after 45 s returns ok=true, exit=-1,
            \\     state="running": not a pass. The pass test is r.exit == 0, never r.ok alone;
            \\     or pass timeout=N.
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
            \\3. edit{path|glob|qid, steps={...}, expect=N}: the bulk edit writes ONLY when the
            \\   total number of changes equals N. With another total, it throws and writes no
            \\   file. dry=true shows the changes and writes nothing (also on subagent.cleanup).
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
            \\  - Rows: query{from="lessons"|"backlog", where={state="open"}}.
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
            \\  filter(xs, pred) -> list
            \\    pred: {field=value} exact | {field={op=value}} | function(x, i) -> boolean |
            \\      a bare {op=value} on a string or a list of strings
            \\    op: contains|prefix|suffix|match|ne|lt|le|gt|ge (match is a regex)
            \\    1 value of a list: {field={["in"]={"a","b"}}} (in is a Lua keyword, so the key
            \\      takes ["in"]; never one_of: an unknown op matches nothing and gives {} with no
            \\      error)
            \\    strings: filter(r.text, {match="fail|warn"}) | filter(names, {contains="TODO"})
            \\  first(xs, pred?) -> 1 item | nil
            \\  map(xs, key_or_fn) -> list (a nil result is left out)
            \\  flat_map(xs, key_or_fn?) -> list: each inner list is spliced in; nil, {} and a
            \\    try(...) failure table add nothing
            \\  pick(xs, {"name","line"}, max?) -> {items, total, text}: a printable result, NOT a
            \\    plain list (p.items[1].name is a field; p[1] is nil). The other helpers
            \\    unwrap it.
            \\    STRICT: a field that no row has throws and names the valid fields (the known
            \\    AST/grep/file fields path, line, lines, bytes, kind, ... do not throw).
            \\    An empty list does not throw: it gives items={} and total=0.
            \\    On unknown rows, check keys(xs[1]) or query{from=..., schema=true} first, or use
            \\    map(xs, fn) for optional fields.
            \\  sort_by(xs, key_or_fn?, "asc"|"desc"?) -> list (default "asc";
            \\    nil keys sort last; stable)
            \\  take(xs, n) -> the first n | take(xs, -n) -> the last n |
            \\    take(xs, n, offset) -> n items from item offset (1-based)
            \\  count(xs) -> integer | count(xs, pred) -> the number of matches | count(nil) -> 0
            \\    count(str, pat) counts a Lua pattern
            \\    count(str, s, true) counts the literal text s
            \\    (on a plain list a string pred is a field test: count(r.rows, "error"))
            \\  count_by(xs, key_or_fn?, top?) -> list of {key, count}, highest count first;
            \\    count_by(names, 15) counts the values of a plain list
            \\  group_by(xs, key_or_fn) -> {[key]=list}
            \\  index_by(xs, key_or_fn) -> {[key]=item} (the last item wins)
            \\  uniq(xs, key_or_fn?) -> list: the first item of each key, in input order (an item
            \\    with a nil key is left out)
            \\  sum(xs, key_or_fn?) -> number
            \\  stats(xs, key_or_fn?) -> {count, sum, min?, max?, avg?} (an empty list gives only
            \\    count=0 and sum=0)
            \\  keys(tbl) -> sorted list of the keys | values(tbl) -> list
            \\  split(s, sep?="\n") -> list (sep is literal text) | join(xs, sep?="\n") -> string
            \\  re.find_all(s, regex) -> list of matches
            \\Chaining with `:` (the free-function form also works; names:map(f) equals
            \\map(names, f)):
            \\  - Each list, tool result (read, grep, query, pick) and string takes the helpers as
            \\    methods. Only `:` finds a helper: a plain d.map is nil.
            \\  - A string takes filter, take, count and split.
            \\  - On a tool result a raw field always wins: query{}.count is the integer field.
            \\    Count rows with count(q) or q:filter(...):count().
            \\  - group_by, index_by and stats return a keyed table, not a list: end the chain
            \\    there.
            \\Default query{from=...} columns (select={...} REPLACES them; name each column that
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
            \\  return try(query{from="files", path="src"}):sort_by("lines", "desc"):take(10)
            \\
            \\  return query{from="files", path="src", glob="**/*.zig"}:sum("bytes")
            \\
            \\  return query{from="runs", limit=20}:filter({state="failed"}):first()
            \\
            \\  return query{from="symbols", path="src/lua"}:filter({kind="fn"}):index_by("name")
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
            ,
        },
        .waits => .{
            .topic = .waits,
            .title = "Waits, background jobs & probes (wait, wait_for, run{job}, procs, stat)",
            .summary = "Exact signatures, return fields, and progress rules for waits and jobs.",
            .body =
            \\Rule: never poll. The end of a child comes as pushed mail. Do your own work, and
            \\call a wait only when no work is left. Do not call a wait or subagent.status in a
            \\loop.
            \\Signatures & return fields (strict -- unknown args or fields throw):
            \\  - local m, why = wait{mail=true, seconds?=30} -> 2 values, NOT a table: m = the
            \\    mail text, or m = nil and why = the reason. Max 120 s. wait{seconds=N} is the
            \\    same call.
            \\  - subagent.wait{ids={"r1","r2"}, mail?=false, seconds?=30} ->
            \\      {[id]={id, state, phase?, reason?, report?, verdict?, text},
            \\       notice?, woke_by?, mail?}
            \\    It returns as soon as ANY listed run ends, or after seconds (max 120); to
            \\    wait for multiple runs, inspect which IDs are still live and call
            \\    subagent.wait again on the remaining IDs. w[id].text is the printable
            \\    status; w[id].report is there after the end of that run. mail=true also
            \\    returns on mail; woke_by is "mail"|"run"|"timeout".
            \\  - run{cmd, background=true} -> {ok=true, exit=-1, state="running", job, text},
            \\    at once.
            \\    A run{} with no timeout that still runs after 45 s returns the same job result:
            \\    not a pass. timeout=N seconds (max 3600) ends the command at N and makes no job.
            \\  - run{job="b1", wait?=60|true, kill?=false} -> {state, exit?, tail, text}
            \\    state is "running"|"ended"|"timeout"|"cancelled"; exit is there after the end.
            \\  - wait_for{job="b1", seconds?=120, every?=2, match?, regex?, fail?,
            \\      progress?, idle_seconds?, max_seconds?} ->
            \\      {found, reason, seconds, line?, tail, text, job?, producer_state?, exit?}
            \\  - wait_for{path="build.log", match="text", seconds?=120}: the same result, for a
            \\    log file.
            \\    NOTE: max_seconds and positive idle_seconds REQUIRE progress="<regex (\d+)>"!
            \\    Without progress, pass only seconds=N (max 120), and wait again when
            \\    reason == "timeout".
            \\  - procs{match?, regex?} ->
            \\      {items={{pid, ppid, etime, rss_kb, job?, command}}, text}
            \\  - stat{path} -> {path, exists, kind?, size?, is_file, is_dir, mtime_ns?, text}
            \\  - disk_free{path?} -> {path, free_bytes, total_bytes, text}
            \\Recipes:
            \\  local j = run{cmd="zig build test", background=true, expect="any"}
            \\  local w = wait_for{job=j.job, seconds=120}
            \\  return { found = w.found, reason = w.reason, exit = w.exit, tail = w.tail }
            \\
            \\  local w = subagent.wait{ids={a.run, b.run}, seconds=120}
            \\  return { a = w[a.run].state, b = w[b.run].state, woke_by = w.woke_by }
            \\
            \\  local m, why = wait{mail=true, seconds=60}
            \\  return { mail = m, why = why }
            \\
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
    try testing.expectEqual(@as(?Topic, null), parse("nonexistent"));
}

test "topics: every native workflow is in the prompts and in the workflow help" {
    const testing = std.testing;
    const NativeWorkflow = @import("../subagent/run.zig").NativeWorkflow;
    const help = @import("../codemode/help.zig");
    const system = @import("system.zig");
    const signature = help.SIGNATURES.get("workflow.start") orelse return error.SignatureMissing;
    const workflow_body = card(.workflow).body;
    var names = std.mem.splitSequence(u8, prompts.NATIVE_WORKFLOW_NAMES, ", ");
    inline for (comptime std.enums.values(NativeWorkflow)) |workflow| {
        const name = @tagName(workflow);
        // The name list holds each tag one time, in the order of the enum.
        try testing.expectEqualStrings(name, names.next() orelse return error.NameMissing);
        const line = "\n  " ++ name ++ ": " ++ comptime prompts.native_workflow_args(workflow);
        try testing.expect(std.mem.find(u8, workflow_body, line) != null);
        try testing.expect(std.mem.find(u8, signature, line) != null);
    }
    try testing.expect(names.next() == null);
    const list = "native names: " ++ prompts.NATIVE_WORKFLOW_NAMES;
    for ([_][]const u8{ prompts.DIRECT_DELEGATE_MAIN, system.PROMPT_MAIN }) |prompt| {
        try testing.expect(std.mem.find(u8, prompt, list) != null);
    }
    for ([_]Topic{ .workflow, .subagent }) |topic| {
        try testing.expect(std.mem.find(u8, card(topic).body, prompts.HIERARCHY) != null);
    }
    try testing.expect(std.mem.find(u8, signature, prompts.NATIVE_ARGS_COMMON) != null);
    const plan = help.SIGNATURES.get("plan") orelse return error.SignatureMissing;
    try testing.expect(std.mem.find(u8, plan, "{title=\"...\" (required)") != null);
}
