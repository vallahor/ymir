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
            \\  - query{from="handoffs", where={run="<run id>"}, full=true}: the handoff that a
            \\    run filed with done{}, whole (where: run, status; newest first).
            \\  - Declarative mode: query{db="app.db", from="items", where={...}, limit=20}.
            \\  - Read-only SELECT or PRAGMA table_info only; credential columns are refused.
            \\  - limit: default 200, max 2000.
            \\  - Cells past 4000 bytes are cut: query{from=..., full=true} keeps up to 32768
            \\    bytes per cell (slice=N keeps N, 1..4000); with sql= use
            \\    json_extract(col,'$.k') or substr(col,1,N) before json.decode.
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
                "Recipe:\n" ++
                "  local w = workflow.start{name=\"lane\", args={task=\"fix src/foo.zig\"}}\n" ++
                "  text(w.text)",
        },
        .subagent => .{
            .topic = .subagent,
            .title = "Subagent lanes (subagent.<verb>{})",
            .summary = "Isolated worktree lanes with query cloning, review/eval, and mail.",
            .body = "Signature:\n" ++
                "  subagent.code|fix|investigate|design|docs{task, accept={...}, " ++
                "query|query_skip,\n" ++
                "    name?, model?, effort?, worktree?, request?}\n" ++
                "  subagent.orchestrator{task|goal, accept?, query|query_skip, name?, model?, " ++
                "effort?}\n" ++
                "  subagent.fix{issue=\"#42\"|pr=\"#88\", task?, accept?}\n" ++
                "  subagent.review{of=\"<run_id>\", task?}\n" ++
                "  subagent.eval{of=\"<run_id>\", task?, accept?}\n" ++
                "  subagent.handoff{id} (restart=true, text=\"...\" for continuation/rework)\n" ++
                "  subagent.cleanup{ids?|filters?, dry?, expect?, discard?}\n" ++
                "  Manage: subagent.list{}, .status{id?}, .wait{ids}, .msg{to, text}, " ++
                ".cancel{id}\n" ++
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
                "    accept={\"zig build check\"}}; text(s.text)",
        },
        .git => .{
            .topic = .git,
            .title = "Git with no shell (git{args={...}, dir?})",
            .summary = "The git command line as a list; a report of the worktree.",
            .body =
            \\Any git command, the subcommand first:
            \\  git{"status", "--short"}; git{"diff", "--cached", "--", "src/a.zig"}
            \\  git{"add", "-A"}; git{"commit", "-m", "Fix the parser"}
            \\  git{"mv", "a.zig", "b.zig"}; git{"rm", "old.zig"}; git{"switch", "-c", "feat"}
            \\  git{args={"log", "--oneline", "-n", "5"}, dir="sub/repo"}
            \\  -> {ok, exit, text, stdout, stderr, truncated?}; text(r) prints r.text
            \\Report of the worktree: git{} (branch, status, log, diff stat);
            \\  git{staged=true, hunks=true}; git{rev="HEAD"}; git{show="REV:PATH"}
            \\Gotchas:
            \\  - A failed git stops the script; expect="any" returns {ok=false, text}:
            \\    local m = git{"merge", "--ff-only", "feat", expect="any"}
            \\  - pcall(git, {"push"}) takes a policy refusal; git has no verb methods.
            \\  - Never shell out to git in run{}.
            \\Recipe:
            \\  git{"add", "-A"}; local c = git{"commit", "-m", "Add the test"}; text(c)
            ,
        },
        .expect => .{
            .topic = .expect,
            .title = "Error handling & mutation guards (expect, always, dry)",
            .summary = "Non-fatal tool errors (expect=\"any\") and replace edit counts (expect=N).",
            .body =
            \\Forms:
            \\  1. Non-fatal errors: pass expect="any" to run{}, git{}, read{}, http{}, grep{}, or
            \\     mcp.* so failures return a structured table (ok=false, text/exit), not a throw.
            \\     expect is "ok" (default), "any" or "fail" (a success is the error); no other word.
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
            \\  - Rows: query{from="lessons"|"backlog", where={state="open"}}.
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
