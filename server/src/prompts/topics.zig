//! On-demand codemode topic cards (loaded like skills via `help{load="<topic>"}`).
//! Pure data with enum-indexed lookups and zero runtime dependencies.

const std = @import("std");
const policy_layers = @import("../policy/layers.zig");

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
            .db, .expect, .lessons => null,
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

pub const VALID_NAMES_CSV = "http, db, mcp, workflow, subagent, git, expect, lessons";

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
            \\  http{url, method?="GET", headers?, query?, body?, json?, body_kind?,
            \\       credentials?|auth?, timeout_ms?=30000, max_response_bytes?=262144}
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
            \\  local data = r.json or json.decode(r.body); text(data.full_name)
            ,
        },
        .db => .{
            .topic = .db,
            .title = "SQLite read-only queries (query{db=..., schema=true|sql=...})",
            .summary = "Read-only SQL SELECT and schema inspection via query{db=...} " ++
                "(4000-byte cell limit).",
            .body =
            \\Signature:
            \\  query{db="project"|"session"|"planner"|"ymir"|id|path, schema?=true,
            \\        sql?, args?, limit?=200, project?}
            \\Returns: {columns, rows={{col=val}}, count, more, text}
            \\Limits & defaults:
            \\  - Prefer query{from=...} for Ymir sessions, runs, events, messages, plans, backlog.
            \\  - Declarative mode: query{db="app.db", from="items", where={...}, limit=20}.
            \\  - Read-only SELECT or PRAGMA table_info only; credential columns are refused.
            \\  - limit: default 200, max 2000.
            \\  - Cells past 4000 bytes are cut: use json_extract(col,'$.k') or substr(col,1,N)
            \\    in SQL before passing cell values to json.decode.
            \\  - Call schema=true (omit sql) first to inspect table and column names + notes.
            \\Recipe:
            \\  local s = query{db="app.db", schema=true}
            \\  local r = query{db="app.db",
            \\    sql="SELECT id, json_extract(meta,'$.tag') AS tag FROM items LIMIT ?", args={20}}
            \\  text(r)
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
            \\  text(help{kind="mcp"})
            \\  -- then call with exact schema fields:
            \\  -- local r = mcp.context7.resolve_library_id{libraryName="zig", query="Io"}
            ,
        },
        .workflow => .{
            .topic = .workflow,
            .title = "Durable workflows (workflow.start|run|resume|patch)",
            .summary = "Multi-step or fan-out durable Lua orchestration backed by a journal.",
            .body =
            \\Signature:
            \\  workflow.start{code|path|name, args?, idempotency_key?} -> {run, text} (main)
            \\  workflow.run{code|path|name, args?, idempotency_key?} -> {run, text}
            \\  workflow.resume{ref} -> {run, text}
            \\  workflow.patch{run, code} -> {run, text}
            \\Native workflows (name=):
            \\  plain, solo, lane, lane_merge, review, review_panel, finding, finding_fan,
            \\  design, docs, integrate
            \\Limits & rules:
            \\  - Use workflow.start for multi-step/fan-out; use subagent.<verb>{} for one slice.
            \\  - lane and lane_merge always run an independent reviewer by default.
            \\  - File path must stay inside the workspace (64 KiB cap).
            \\  - Completion arrives as pushed mail (no polling; in-script:
            \\    local m, why = wait{mail=true} -> str | nil, why).
            \\Recipe:
            \\  local w = workflow.start{name="lane",
            \\    args={task="fix src/foo.zig", accept={"zig build check"}}}
            \\  text(w.text)
            ,
        },
        .subagent => .{
            .topic = .subagent,
            .title = "Subagent lanes (subagent.<verb>{})",
            .summary = "Isolated worktree lanes with query cloning, review/eval, and mail.",
            .body =
            \\Signature:
            \\  subagent.code|fix|investigate|design|docs{task, accept={...}, query|query_skip,
            \\    name?, model?, effort?, worktree?, request?}
            \\  subagent.orchestrator{task|goal, accept?, query|query_skip, name?, model?, effort?}
            \\  subagent.fix{issue="#42"|pr="#88", task?, accept?}
            \\  subagent.review{of="<run_id>", task?}
            \\  subagent.eval{of="<run_id>", task?, accept?}
            \\  subagent.handoff{id} (restart=true, text="..." for continuation/rework)
            \\  subagent.cleanup{ids?|filters?, dry?, expect?, discard?}
            \\  Manage: subagent.list{}, .status{id?}, .wait{ids}, .msg{to, text}, .cancel{id}
            \\Returns: {run, role, text}
            \\Rules:
            \\  - Use verb subcalls only (never bare subagent{}).
            \\  - Scout first: run query{}/grep{} first and pass query={{clone=r.qid}} so children
            \\    start grounded (or name target paths in task).
            \\  - Never poll children; completions arrive as pushed mail
            \\    (in-script: local m, why = wait{mail=true} -> str | nil, why).
            \\Recipe:
            \\  local g = grep{pattern="target", path="src", regex=false}
            \\  local s = subagent.code{task="fix src/foo.zig", query={{clone=g.qid}},
            \\    accept={"zig build check"}}; text(s.text)
            ,
        },
        .git => .{
            .topic = .git,
            .title = "Typed Git operations (git.<verb>{})",
            .summary = "Structured git read/write verbs without shelling out to git in run{}.",
            .body =
            \\Read verbs:
            \\  git.status{dir?, paths?}
            \\  git.diff{dir?, base?, rev?, range?, staged?, paths?, names?, stat?, hunks?}
            \\  git.log{dir?, base?, rev?, range?, paths?, limit?, files?}
            \\  git.show{dir?, spec?|rev?, path?, from?, stat?, hunks?}
            \\  git.blame{dir?, path, from?, to?, rev?}; git.rev_parse{dir?, ref?, short?}
            \\  git.branches{dir?, all?, remotes?, limit?}; git.tags{...}; git.stashes{...}
            \\Write verbs:
            \\  git.add{dir?, paths?, all?, update?}; git.commit{dir?, message, all?, amend?}
            \\  git.switch{dir?, branch, create?, detach?, force?}; git.branch|restore|reset|push
            \\Gotchas:
            \\  - git.show defaults to stat/summary; pass hunks=true (or patch=true) for patch.
            \\  - Never shell out to git in run{}; use git.<verb>{} directly.
            \\Recipe:
            \\  local d = git.diff{staged=true, hunks=true}; text(d)
            ,
        },
        .expect => .{
            .topic = .expect,
            .title = "Error handling & mutation guards (expect, always, dry)",
            .summary = "Non-fatal tool errors (expect=\"any\") and replace edit counts (expect=N).",
            .body =
            \\Forms:
            \\  1. Non-fatal errors: pass expect="any" to run{}, read{}, http{}, grep{}, or mcp.*
            \\     so failures return a structured table (ok=false, text/exit) instead of throwing.
            \\     Add always=true when you also want the call not to short-circuit in a sequence.
            \\  2. Replace-edit match guard: edit{glob=..., steps={{find=..., with=...}}, expect=N}
            \\     applies ONLY if total matches equal N; otherwise fails cleanly with zero writes.
            \\  3. Preview without writing: pass dry=true on replace edit or subagent.cleanup.
            \\Recipe:
            \\  local r = run{cmd="zig build check", expect="any"}
            \\  if not r.ok then text(r.tail) end
            \\  edit{glob="src/**/*.zig", steps={{find="old", with="new"}}, expect=3, dry=true}
            ,
        },
        .lessons => .{
            .topic = .lessons,
            .title = "Project lessons, decisions & backlog (lessons{}, backlog{}, request{})",
            .summary = "Query recorded project decisions, postmortems, and session requests.",
            .body =
            \\Signature:
            \\  lessons{about?, file?, symbol?, since?, topic?, limit?=5, id?, full?, items?=false}
            \\  backlog{add?, kind?="task"|"question", id?, done?, blocked?, state?, answer?}
            \\  request{text?, kind?, id?, state?, run?, rank?, done?, blocked?, decision?}
            \\Limits & defaults:
            \\  - lessons limit: default 5, max 20; pass id=N, full=true for the full file.
            \\  - Check recorded decisions before picking defaults, backends, or wording.
            \\Recipe:
            \\  text(lessons{about="http", limit=5})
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
