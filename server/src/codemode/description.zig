//! The codemode tool description that the model reads: the four agent forms (main, orchestrator,
//! subagent, oracle), built from fixed pieces in one order (docs 03b section 1).
//!
//! The bench numbers and the payload ceilings were measured with these bytes, so a change of a
//! text is a hypothesis to measure before it ships.
//! The outcome lines are those of the pieces on: `order` and `expect` (docs 03b section 7).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const outcome_pieces = @import("../harness/outcome_pieces.zig");
pub const PromptVariant = @import("../settings/table.zig").PromptVariant;

/// The preference head, first when the setting `codemode_preferred` is on (or absent).
const PREFERENCE_START = "Prefer codemode over ";
const PREFERENCE_END = " and single calls for 2+ reads, searches " ++
    "or lsp calls, loops, output filtering and any ;, && or | chain. ";
const BATCH_START =
    "Use one codemode script for reads, searches and lookups needed for the next decision, " ++
    "including follow-ups you can select in Lua; prefer it to ";
const BATCH_END = " for loops, output filtering and any ;, && or | chain. ";
pub const PREFERENCE_HEAD = PREFERENCE_START ++ "bash" ++ PREFERENCE_END;
pub const PREFERENCE_BATCH = BATCH_START ++ "bash" ++ BATCH_END;
pub const PREFERENCE_POWERSHELL = PREFERENCE_START ++ "powershell" ++ PREFERENCE_END;
pub const PREFERENCE_BATCH_POWERSHELL = BATCH_START ++ "powershell" ++ BATCH_END;
/// Left out of the preference head when codemode is the only tool sent.
pub const DIRECT_CLAUSE = "Direct calls stay for one isolated operation or a project script; ";
pub const PREFERENCE_TAIL = "ymir_* tools run only in codemode.";
/// The end of bash's description while the preference is on, after a space: the choice is made
/// where bash is picked.
pub const BASH_PREFERENCE = "One command or project script; chains of grep, sed, cat, ls or git " ++
    "(;, &&, |) belong in codemode.";

/// The head up to the call-order clause.
const HEAD_CALLS =
    \\Harness: codemode composes Ymir's native tools in bounded Lua 5.4. Native permissions and validation still apply. Calls can change files or start processes; this is not a transaction and completed effects are not rolled back.
    \\Calls and returns:
    \\  tools.NAME{field=value} returns text by default. tools.NAME(args,{structured=true}) returns tool-specific data, not a universal wrapper. Plain read: {path,first,last,total,lines}; symbol/outline/region read: {path,items={{name,first,last,path?}}} (no top-level lines/text); symbols or kinds+body add item.text; grep: {items={{path,line,col,text}},truncated}; other tools usually {text,metadata?,navigation?}. Call tools and helpers directly; a wrong field is named with the valid fields (a missing one before any effect). signature(name), contract(name): the full form.
    \\  Helpers have no tools. prefix and keep their own contracts: tests{packages?, names?, seconds?} -> r; text(r.text) prints the counts, each failure with its code, leaks and cache notes. Fields (r.ok, r.passed, r.ran, r.cached, r.failed, r.failures, r.leaks, r.log) are for decisions in the script. read_all(path) is a helper, not tools.read_all.
    \\  Call tools and helpers directly
;
/// The call-order clause of the head without the `order` piece.
pub const ORDER_FROM = "; independent calls already run in parallel, and a value is awaited " ++
    "only when the code uses it.";
/// The `order` piece: the explicit call order, in place of `ORDER_FROM`.
pub const ORDER = ". Calls run in script order. Only reads (read, grep, find, ls, lsp, scout, " ++
    "git, db) may start early; edits, commands, checks, tests and MCP calls wait for everything " ++
    "before them and do not start after an earlier failure.";

/// The head from the failures paragraph to the exploration lines.
const HEAD_FAILURES =
    \\
    \\Failures and effects: syntax errors run no code. An uncaught tool error stops the chunk; pcall catches the error, not its effects. Catch only understood failures: catch independent read-only misses with pcall; never replay earlier writes. Plain bash nonzero exits raise; structured bash nonzero exits return ok=false/exit without raising, but admission/refusal still raises. check/tests/headless can return diagnostics/test failures without raising: inspect results before dependent actions.
    \\Output: intermediate results are not printed automatically. Emit selected evidence with text(v) or return v. check returns ok, report, items: emit report, not only ok. Keep failures, completeness flags and log paths. Process structured data inside Lua; a truncated preview is not complete JSON. If cut, use its whole-output file if available; never repeat effects to recover output.
    \\
    \\Discover and edit:
    \\  File calls: tools.read{path, offset?, limit?, symbol?, outline?}; tools.edit{path, oldText, newText}; tools.write{path, content}. oldText must match once; include enough exact surrounding context. edits={{oldText,newText},...} validates ordered edits before writing that file.
    \\  Exploration: place not known yet (a concept, a keyword, a name with many uses): one tools.scout call returns the hits and the code they are in. A known path, symbol or line goes to read. Evidence already shown (a brief, an earlier scout) comes first: explore only gaps or changed files.
++ "\n  Scout: text(tools.scout{path=\"src\",queries={{id=\"h\",op=\"occurrences\"," ++
    "pattern=\"retry\"},{id=\"b\",op=\"body\",from=\"h\"},{id=\"d\",op=\"definition\"," ++
    "symbol=\"send\"}},view=\"full\"}) -- 1-8 queries; from= uses an earlier query's hits; " ++
    "ops: orient files symbols body occurrences references definition; literal pattern. " ++
    "Cite its rows (path:line); do not reread. By id: scout{recall=\"s3-ab\"} reprints";
/// Appended to the Scout line only when the agent can delegate (`subagent.code`).
pub const SCOUT_CLONE_HANDOFF =
    "; subagent.code{task=..., accept={\"<check>\"}, scout={{clone=\"s3-ab\"}}} hands it on";
/// Only when an LSP server covers a project file type.
pub const LSP_LINE =
    \\  tools.lsp{action="definition"|"references"|"hover"|"symbols"|"diagnostics", path?, symbol?, line?, column?, query?}. LSP definition/references need a file path, not a folder.
    \\
;
/// Only when a tree-sitter grammar covers a project file type.
pub const TS_LINE =
    \\  Structure: tools.read{path="src/a.c",outline=true}, then symbols={"A","B"}; tools.read{path="src",symbol="main",callers=true}; refs{name="old_name",path="src"} for uses with enclosing definitions; region{path="src/a.c",line=12}; where{text="no such file",path="src"}.
    \\
;
/// The head from the search line to the end of the `Helpers (` line.
const HEAD_SEARCH =
    \\  Search: tools.grep{pattern="main",path="src",glob="*.c"}; structured items have path,line,col,text,symbol,kind; expand="definition" adds def={name,kind,first,last}. tools.ls{path="src"}; tools.find{path="src",pattern="*.c"} (skips hidden and ignored folders).
    \\  Repo: git{base?, rev?, range?, paths?, names?, log?, show="REV:PATH", blame={path,from?,to?}} returns text; hunks=true: patches; no stat/diff/patch/staged fields (index: tools.bash{command="git diff --cached"}). dir="/path/to/worktree" switches repositories. lessons{about?, file?, symbol?, topic?, limit?} returns text; lesson{topic, title?, symptom, cause, fix, cites?}; tools.skill{load|select|drop|deselect="name"}.
    \\  Symbol history: git{history={path, symbol, n?}} traces a definition from HEAD.
++ "\n  Query: query{from=..., where?, select?, agg?, group?, having?, order?, limit?, " ++
    "format?} -> {rows,count,more,qid,text}. Ymir data (runs, events, mail, messages, " ++
    "plans, steps, criteria, entries, lessons, settings): query{from=\"runs\", " ++
    "where={state=\"failed\"}, select={\"id\",\"plan.title\",\"error\"}, limit=5}; " ++
    "generic SQLite: db=\"path.db\"|\"project\"|\"planner\"|\"session\", with={...}. " ++
    "Repo/AST (files, symbols, calls, strings, comments, imports, refs, headings, " ++
    "code_blocks, links, pairs, ast): query{from=\"calls\", path=\"src\", " ++
    "where={callee=\"send\"}} or from=\"ast\", lang=\"zig\", match=\"(...)\". " ++
    "Virtual tables: Files (json, jsonl, sections, zon, toml, csv, env), Graph " ++
    "(imports, callers), Git (commits, diff, hunks, blame, status, branches, " ++
    "git_coupled, git_churn, symbol_history), Obs (logs, procs, diagnostics). " ++
    "Page/refine/pipe via continue=r.qid, from=r.qid, recall=r.qid, or " ++
    "from=r.qid, to=\"...\" / paths=r.qid; contract(\"query\"): full spec.\n\n" ++
    \\Examples:
    \\Edit and check: local p="src/a.c"; claim{paths={p}}; tools.edit{path=p,edits={{oldText="a = 1",newText="a = 2"},{oldText="a = 2",newText="a = 3"}}}; local ok,report=check{paths={p}}; text(report); if not ok then return end; text(tools.bash{command="<test>"})
    \\Small projection: local r=tools.grep({pattern="main",path="src"},{structured=true}); text(pick(r,{"path","line"}))
    \\
++ "\nRefactor: text(edit_files{glob=\"src/**/*.c\",steps={{find=[=[\\bold_name\\b]=]," ++
    "with=\"new_name\",regex=true,kinds={\"code\"}},{insert=\"#include <new.h>\"," ++
    "after=\"^[#]include \",last=true}}})\n" ++
    \\
    \\Repo state: text(git{})
    \\
++ "\nShell to codemode (bash stays for builds, git commit/merge and project scripts; " ++
    "inline interpreter one-liners are blocked in bash, use Lua instead):\n" ++
    \\  cat/sed/head -> tools.read{path="src/a.c",offset=10,limit=31}; wc -l -> tools.read({path="src/a.c",limit=1},{structured=true}).total
    \\  tail/log waits -> tail{path="run.log",n=30,match="ERROR"}; wait_for{path="run.log",match="EXIT",seconds=120}; processes -> procs{match="X"}. match is literal unless regex=true. Prefer an owned job when a producer can fail.
    \\  Background command -> local j=tools.bash({command="sleep 9; make",background=true},{structured=true}).job; ...; local r=tools.bash({job=j,wait=120},{structured=true}) (r.state, r.exit, r.tail). Foreground bash defaults to 120 s; set timeout=N for longer work.
    \\  Build/test chain -> steps{{"build","make"},{"test","make test"}}; project tests -> tests{packages={"pkg"}} (inspect ok, failures, leaks and log).
++ "\n  Check, fmt, tests -> steps{filters={\"name\"}, base?=\"main\"} " ++
    "(stops on first failure; pass checks=\"from_run\" or checks=r to done{}).\n" ++
    \\  sqlite3 -> db{name="F",sql="SELECT ..."}.rows; session messages -> transcript{id="ID"}; jq -> read_json("f.json"), jsonl("f.jsonl"), json.decode(s).
    \\  Bulk -> review preview paths/counts; use expect=N justified by scope, not copied from total, instead of dry=true. Claims files; mismatch stops before writes.
    \\
    \\Lua:
++ "\n" ++
    "  Strings: regex, backslashes and multi-line text go in long brackets, as in " ++
    "[=[a\\.b]=]; text containing ]=] needs [==[...]==]. re.find/match/gmatch/gsub take " ++
    "regex (RE2-like: \\d \\w \\b (?:...); no lookaround or backreferences); string.* take " ++
    "Lua patterns (%d %w %s); fmt is string.format. No io, os, require or setmetatable. " ++
    "Also string.lines(s), json.encode, store(key,value), load(key).\n" ++
    "  Lua, not JS/Python/Go: not x, a ~= b, if c then ... elseif d then ... end, " ++
    "for _,v in ipairs(t) do ... end, for l in string.lines(s) do (one value per line), " ++
    "x = x + 1 (no +=), #t is a length, .. joins text (+ is only for numbers; " ++
    "tostring(v) for a boolean or nil), nil (no null), no continue (goto next ... ::next::), " ++
    "local a, b = f(). A field of a result goes inside the call: text(f(x).text), " ++
    "never text(f(x)).text.\n" ++
    "Helpers (\"-> a, b\": several values, not a table): pick, read_lines, around, outline, " ++
    "region, refs, where, check, claim, git, git_data, search, stacks, replace_all, tail, " ++
    "wait_for, procs; me(), parent(), siblings(); db (read-only SELECT: project, " ++
    "session, planner, a session or run id), transcript{id}.";
/// The head with every optional line and the parallel-calls clause.
pub const DESC_HEAD =
    HEAD_CALLS ++ ORDER_FROM ++ HEAD_FAILURES ++ SCOUT_CLONE_HANDOFF ++ ".\n" ++ LSP_LINE ++
    TS_LINE ++ HEAD_SEARCH;

/// Main sessions and orchestrators only: an agent that cannot plan does not get it. It starts
/// with a line break: DESC_HEAD ends without one, and DESC_TAIL starts with one.
pub const DELEGATE =
    "\nFor isolated implementation, use subagent.code{} in its managed worktree; " ++
    "no manual git worktree add.\n" ++
    "Brief: base, scope, dependencies, limits, acceptance checks and report.\n" ++
    \\Pass the code you read in the brief to spare a reread.
    \\text(subagent.code{task=[=[<goal, scope, check, report>
    \\Evidence: <path:lines: what they show>
    ++ "\nFirst script: <next call>]=],name=\"<2-5 words>\"," ++
    "accept={\"<check>\"},scout={{clone=\"<scout id>\"}}})\n" ++
    "No scout id: scout={{path=\"<file or folder>\"}}, or name the files in the task: " ++
    "subagent runs their scout. scout_skip=\"<why>\" only for a task with no checkout source.\n" ++
    \\Use pushed mail; work or end turn. Wait only on explicit user wait or a blocking dependency with no useful work left; no polling. Verify acceptance, review and integration before closing a step.
    ;
pub const TAIL =
    "\n" ++
    "Coordination (implicit run, plan, step, parent; a refusal names the fix): " ++
    "plan{step=N,state=?,brief=?} changes a step; plan{} shows; plan=ID: another plan. " ++
    "subagent.code|fix|investigate|design|docs|review{of=}|eval{of=}|specialist{name=} -> " ++
    "{run,role,text} (inline=true: stage checklist + schema, starts nothing); " ++
    "subagent.list|status|msg|cancel|wait|handoff|cleanup.\n" ++
    "workflow.start (main: async, its end comes as mail)|run (orchestrator)|resume|patch; " ++
    "inline=true: you run each stage and deliver{} ends it (signature(\"workflow\")).\n" ++
    "done{status=pass|issues|blocked,summary,checks={{cmd,exit}|{n,pass}}}: your own work " ++
    "ends; a pass result closes its workflow step. " ++
    "deliver{verb,status,summary,checks?,result?}: main/oracle/orchestrator ends an inline " ++
    "stage.\n" ++
    "msg{to?=parent,text,call?,reply?,urgent?} (to an ended own child: resumes it). " ++
    "wait{mail=true}.\n" ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}. Also agent.oracle{question,handoff},
    ++ " agent.status{}, decisions, ask_user; checkpoint and rewind act after the script.";
/// Tail for subagents, oracles, and restricted runs without subagent delegation in their catalog.
pub const SUBAGENT_TAIL =
    "\n" ++
    "Coordination (implicit run, plan, step, parent; a refusal names the fix): " ++
    "plan{step=N,state=?,brief=?} changes a step; plan{} shows; plan=ID: another plan.\n" ++
    "done{status=pass|issues|blocked,summary,checks={{cmd,exit}|{n,pass}}}: your own work " ++
    "ends; a pass result closes its workflow step.\n" ++
    "msg{to?=parent,text,call?,reply?,urgent?}. wait{mail=true}.\n" ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}. Also decisions, ask_user;
    ++ " checkpoint and rewind act after the script.";
/// The end of the `Helpers (` line for a subagent that must file a report.
pub const REPORT_HELPER = " Last: " ++
    "done{status=\"pass\"|\"issues\"|\"blocked\",summary,checks,issues,not_checked,red_green} " ++
    "files your result (a run that changed no files needs no checks).";

/// The head of the project's own lines (`.ymir/notes.json`, key `codemode`).
pub const PROJECT_HEAD = "\nShell to codemode in this project:";

/// The `expect` piece, before the other outcome lines.
pub const EXPECT = "Outcomes: every call and helper takes expect=\"ok\" (default), \"fail\" or " ++
    "\"any\". A failure the script does not read (r.ok, r.exit, check's ok) stops the run " ++
    "before the next call with effects; reads still run. expect=\"fail\" or \"any\" gives a " ++
    "raising call's error as its value. A call with always=true runs even after a stop (a " ++
    "restore).";

const REVERT = "Undo: local e=tools.edit({...},{structured=true}) ... e:revert(); or local " ++
    "m=mark{paths?={...}} ... revert(m) (every change since the mark, in reverse order). " ++
    "Hash-checked: a file changed by someone else is a conflict; created files are removed; " ++
    "no git needed. A restore after a failure: revert{m, always=true}.";

const TPL = "One call: verify, and in the same script read the failing lines if it fails: " ++
    "local r=tests{...}; if not r.ok then <read the failure ranges with offset/limit> end";

/// The agent the description is for (docs 03b section 1.2).
pub const Form = enum {
    main,
    orchestrator,
    subagent,
    oracle,

    /// The agent can plan and delegate: it gets `DELEGATE`.
    pub fn plans(form: Form) bool {
        return switch (form) {
            .main, .orchestrator => true,
            .subagent, .oracle => false,
        };
    }
};

/// What the description of one agent depends on.
pub const Options = struct {
    form: Form,
    variant: PromptVariant = .reference,
    /// The setting `codemode_preferred`; absent means on.
    preferred: bool = true,
    /// Codemode is the only tool sent (the tools mode `codemode`).
    tools_only: bool = false,
    powershell: bool = false,
    /// The project's shell-to-codemode lines, in their order.
    project_lines: []const []const u8 = &.{},
    /// An LSP server covers a project file type.
    lsp: bool = false,
    /// A tree-sitter grammar covers a project file type.
    tree_sitter: bool = false,
    /// The run must file a report: a subagent only.
    report: bool = false,
    /// The outcome pieces on (`YMIR_OUTCOME`) select the order clause and outcome lines.
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
    /// Whether the active tool catalog exposes `subagent` delegation. Null follows `form.plans()`.
    subagent_available: ?bool = null,
    /// Whether the active tool catalog exposes `commitment`. Null follows `form.plans()`.
    commitment_available: ?bool = null,

    pub fn can_delegate(options: Options) bool {
        return options.subagent_available orelse options.form.plans();
    }
};

/// The codemode description, in `arena`. The order of the pieces: the preference head, the head
/// (its LSP and tree-sitter lines when the project has them), the report helper, the delegate
/// lines, the tail, the project lines, and the outcome lines.
pub fn build(arena: Allocator, options: Options) Allocator.Error![]const u8 {
    assert(!options.report or options.form == .subagent);
    var out: std.ArrayList(u8) = .empty;
    if (options.preferred) {
        const head = if (options.variant == .batch_reads)
            (if (options.powershell) PREFERENCE_BATCH_POWERSHELL else PREFERENCE_BATCH)
        else
            (if (options.powershell) PREFERENCE_POWERSHELL else PREFERENCE_HEAD);
        try out.appendSlice(arena, head);
        if (!options.tools_only) try out.appendSlice(arena, DIRECT_CLAUSE);
        try out.appendSlice(arena, PREFERENCE_TAIL ++ "\n");
    }
    try out.appendSlice(arena, HEAD_CALLS);
    try out.appendSlice(arena, if (options.outcome.contains(.order)) ORDER else ORDER_FROM);
    if (options.variant == .exact_anchor) {
        try append_variant(
            &out,
            arena,
            HEAD_FAILURES,
            "oldText must match once; include enough exact surrounding context.",
            "Build oldText from the exact file bytes (including tabs and spaces), " ++
                "with enough unchanged context to match once.",
        );
    } else try out.appendSlice(arena, HEAD_FAILURES);
    if (options.can_delegate()) try out.appendSlice(arena, SCOUT_CLONE_HANDOFF);
    try out.appendSlice(arena, ".\n");
    if (options.lsp) try out.appendSlice(arena, LSP_LINE);
    if (options.tree_sitter) try out.appendSlice(arena, TS_LINE);
    switch (options.variant) {
        .ready_edit => try append_variant(
            &out,
            arena,
            HEAD_SEARCH,
            "Edit and check: local p=\"src/a.c\"; claim{paths={p}}; ",
            "Edit and check on a path ready for editing: local p=\"src/a.c\"; ",
        ),
        .scout_at_search => try append_variant(
            &out,
            arena,
            HEAD_SEARCH,
            "  Search: tools.grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
                "structured items have path,line,col,text,symbol,kind;",
            "  Search (a count, a file list, or a pattern in a known file; a place not " ++
                "known yet goes to scout): tools.grep{pattern=\"main\",path=\"src\"," ++
                "glob=\"*.c\"}; structured items have path,line,col,text,symbol,kind;",
        ),
        .shell_pairs => try append_variant(
            &out,
            arena,
            HEAD_SEARCH,
            "  cat/sed/head -> tools.read{path=\"src/a.c\",offset=10,limit=31}; " ++
                "wc -l -> tools.read({path=\"src/a.c\",limit=1},{structured=true}).total",
            "  cat/sed/head -> tools.read{path=\"src/a.c\",offset=10,limit=31}; " ++
                "wc -l -> tools.read({path=\"src/a.c\",limit=1},{structured=true}).total; " ++
                "grep/rg -> tools.grep or refs{name=\"X\",path=\"src\"}; " ++
                "find/ls -> tools.find, tools.ls; git log/diff/show -> git{}",
        ),
        .reference,
        .batch_reads,
        .exact_anchor,
        .check_in_edit_call,
        .guide_single_read,
        .shell_result,
        => try out.appendSlice(arena, HEAD_SEARCH),
    }
    if (options.powershell) {
        // Only rewrite built-in examples, not project-supplied text.
        var rendered = out.items;
        for ([_]struct { []const u8, []const u8 }{
            .{ "tools.bash", "tools.powershell" },
            .{ "Plain bash", "Plain powershell" },
            .{ "structured bash", "structured powershell" },
            .{ "bash stays", "powershell stays" },
            .{ "in bash", "in powershell" },
            .{ "sleep 9; make", "Start-Sleep -Seconds 9; make" },
            .{ "Foreground bash", "Foreground powershell" },
        }) |pair| rendered = try std.mem.replaceOwned(u8, arena, rendered, pair[0], pair[1]);
        out = .fromOwnedSlice(rendered);
    }
    if (options.report) try out.appendSlice(arena, REPORT_HELPER);
    if (options.can_delegate()) {
        try out.appendSlice(arena, DELEGATE);
        try out.appendSlice(arena, TAIL);
    } else {
        try out.appendSlice(arena, SUBAGENT_TAIL);
    }
    if (options.project_lines.len > 0) {
        try out.appendSlice(arena, PROJECT_HEAD);
        for (options.project_lines) |line| try out.print(arena, "\n  {s}", .{line});
    }
    if (options.outcome.contains(.expect)) try out.appendSlice(arena, "\n" ++ EXPECT);
    if (options.outcome.contains(.revert)) try out.appendSlice(arena, "\n" ++ REVERT);
    // With the guide on, it provides the template after an edit instead.
    if (options.outcome.contains(.tpl) and !options.outcome.contains(.guide)) {
        try out.appendSlice(arena, "\n" ++ TPL);
    }
    return out.items;
}

/// Fix the replacement span at build time; a missing or repeated anchor is an error.
fn append_variant(
    out: *std.ArrayList(u8),
    arena: Allocator,
    comptime original: []const u8,
    comptime old: []const u8,
    comptime new: []const u8,
) Allocator.Error!void {
    const adjusted = comptime changed: {
        @setEvalBranchQuota(20_000);
        assert(std.mem.count(u8, original, old) == 1);
        const first = std.mem.find(u8, original, old).?;
        break :changed original[0..first] ++ new ++ original[first + old.len ..];
    };
    try out.appendSlice(arena, adjusted);
}

/// The project's own notes, committed with the repo: its `codemode` lines end the description.
pub const NOTES_FILE = ".ymir/notes.json";
const NOTES_BYTES_MAX = 1024 * 1024;

/// The `codemode` lines of `<root>/.ymir/notes.json`, in `arena`. No file, a file that is not a
/// JSON object or no `codemode` array: none. An entry that is not a non-empty string is skipped.
pub fn project_lines(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
) Allocator.Error![]const []const u8 {
    const path = try std.fs.path.join(arena, &.{ root, NOTES_FILE });
    const data = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(NOTES_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        data,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (value != .object) return &.{};
    const lines = value.object.get("codemode") orelse return &.{};
    if (lines != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (lines.array.items) |item| {
        if (item != .string or item.string.len == 0) continue;
        try out.append(arena, item.string);
    }
    return out.items;
}

const testing = std.testing;

fn reference_contains_text(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("expected substring: {s}\nactual: {s}\n", .{ needle, haystack });
    return error.TestExpectedSubstring;
}

// reference: src/agent_core/payload_size_test.odin:30
test "reference: codemode payload failure contract" {
    const head = DESC_HEAD;
    for ([_][]const u8{
        "Native permissions and validation still apply",
        "this is not a transaction and completed effects are not rolled back",
        "tools.NAME{field=value} returns text by default",
        "returns tool-specific data, not a universal wrapper",
        "symbol/outline/region read: {path,items=",
        "no top-level lines/text",
        "LSP definition/references need a file path, not a folder",
        "Helpers have no tools. prefix and keep their own contracts",
        "Call tools and helpers directly; a wrong field is named with the " ++
            "valid fields",
        "syntax errors run no code",
        "pcall catches the error, not its effects",
        "independent calls already run in parallel",
        "intermediate results are not printed automatically",
        "Keep failures, completeness flags and log paths",
        "a truncated preview is not complete JSON",
        "never repeat effects to recover output",
        "structured bash nonzero exits return ok=false/exit without raising, " ++
            "but admission/refusal still raises",
        "check/tests/headless can return diagnostics/test failures without " ++
            "raising: inspect results before dependent actions",
        "check returns ok, report, items: emit report, not only ok",
        "one tools.scout call returns the hits and the code they are in",
        "oldText must match once; include enough exact surrounding context.",
        "catch independent read-only misses with pcall; never replay earlier " ++
            "writes",
        "tools.read{path, offset?, limit?, symbol?, outline?}; " ++
            "tools.edit{path, oldText, newText}; tools.write{path, content}",
        "read_all(path) is a helper, not tools.read_all",
        "tests{packages?, names?, seconds?} -> r; text(r.text) prints the " ++
            "counts, each failure with its code, leaks and cache notes. Fields " ++
            "(r.ok, r.passed, r.ran, r.cached, r.failed, r.failures, r.leaks, " ++
            "r.log) are for decisions in the script.",
        "tools.lsp{action=\"definition\"|\"references\"|\"hover\"|\"symbols\"|\"diagnost" ++
            "ics\", path?, symbol?, line?, column?, query?}",
        "lessons{about?, file?, symbol?, topic?, limit?} returns text; " ++
            "lesson{topic, title?, symptom, cause, fix, cites?}",
        "long brackets, as in [=[a\\.b]=]",
        "no stat/diff/patch/staged fields",
        "text containing ]=] needs [==[...]==]",
        "signature(name), contract(name): the full form",
        "text(pick(r,{\"path\",\"line\"}))",
        "edits={{oldText,newText},...} validates ordered edits before writing " ++
            "that file",
        "dry=true",
        "expect=N justified by scope, not copied from total",
        "\nHelpers (",
    }) |contract| try reference_contains_text(head, contract);
    for ([_][]const u8{
        "plan{step",
        "subagent.code",
        "done{status",
        "msg{to",
        "subagent.list|status|msg|cancel|wait|handoff|cleanup",
        "wait{mail=true}",
    }) |form| try reference_contains_text(TAIL, form);
    try testing.expect(std.mem.find(u8, TAIL, "tools.ymir_") == null);
    try testing.expect(std.mem.find(u8, head, "a failure raises (a bash exit other than 0 too)") ==
        null);
    try testing.expect(std.mem.find(u8, head, "tools.bash{command=\"ls src\"}") == null);
}

/// The fixed project of the form tests: two project lines, a tree-sitter grammar, no LSP server.
const PROJECT_LINES = [_][]const u8{
    "zig build check -> check{}",
    \\rg PATTERN src -> tools.grep{pattern="PATTERN",path="src"}
};

test "codemode description: role forms gate delegation and report helper" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const main = try build(arena, .{
        .form = .main,
        .project_lines = &PROJECT_LINES,
        .tree_sitter = true,
    });
    const orch = try build(arena, .{
        .form = .orchestrator,
        .project_lines = &PROJECT_LINES,
        .tree_sitter = true,
    });
    try testing.expectEqualStrings(main, orch);
    try testing.expect(std.mem.find(u8, main, DELEGATE) != null);
    try testing.expect(std.mem.find(u8, main, "subagent.code") != null);
    try testing.expect(std.mem.find(u8, main, REPORT_HELPER) == null);
    try testing.expect(std.mem.find(u8, main, PROJECT_HEAD) != null);
    for (PROJECT_LINES) |line| try testing.expect(std.mem.find(u8, main, line) != null);

    const subagent_report = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.find(u8, subagent_report, DELEGATE) == null);
    try testing.expect(std.mem.find(u8, subagent_report, REPORT_HELPER) != null);
    try testing.expect(std.mem.find(u8, subagent_report, PROJECT_HEAD) == null);

    const subagent_plain = try build(arena, .{ .form = .subagent });
    const oracle = try build(arena, .{ .form = .oracle });
    try testing.expectEqualStrings(subagent_plain, oracle);
    try testing.expect(std.mem.find(u8, oracle, DELEGATE) == null);
    try testing.expect(std.mem.find(u8, oracle, REPORT_HELPER) == null);
}

test "codemode description: preference toggle adds or removes only the first line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const on = try build(arena, .{ .form = .main, .preferred = true, .tree_sitter = true });
    const off = try build(arena, .{ .form = .main, .preferred = false, .tree_sitter = true });
    const first_nl = std.mem.findScalar(u8, on, '\n') orelse return error.MissingPreferenceLine;

    try testing.expect(std.mem.startsWith(
        u8,
        on,
        PREFERENCE_HEAD ++ DIRECT_CLAUSE ++ PREFERENCE_TAIL ++ "\n",
    ));
    try testing.expect(std.mem.find(u8, off, PREFERENCE_HEAD) == null);
    try testing.expect(std.mem.find(u8, off, DIRECT_CLAUSE) == null);
    try testing.expect(std.mem.find(u8, off, PREFERENCE_TAIL) == null);
    try testing.expectEqualStrings(on[first_nl + 1 ..], off);
}

test "codemode description: tools-only and tooling flags toggle their clauses" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const tools_only_lsp = try build(arena, .{
        .form = .oracle,
        .tools_only = true,
        .lsp = true,
    });
    try testing.expect(std.mem.startsWith(
        u8,
        tools_only_lsp,
        PREFERENCE_HEAD ++ PREFERENCE_TAIL ++ "\n",
    ));
    try testing.expect(std.mem.find(u8, tools_only_lsp, DIRECT_CLAUSE) == null);
    try testing.expect(std.mem.find(u8, tools_only_lsp, LSP_LINE) != null);
    try testing.expect(std.mem.find(u8, tools_only_lsp, TS_LINE) == null);

    const ts_only = try build(arena, .{ .form = .oracle, .tree_sitter = true });
    try testing.expect(std.mem.find(u8, ts_only, DIRECT_CLAUSE) != null);
    try testing.expect(std.mem.find(u8, ts_only, LSP_LINE) == null);
    try testing.expect(std.mem.find(u8, ts_only, TS_LINE) != null);

    const neither = try build(arena, .{ .form = .oracle });
    try testing.expect(std.mem.find(u8, neither, LSP_LINE) == null);
    try testing.expect(std.mem.find(u8, neither, TS_LINE) == null);
}

test "codemode description: without the order and expect pieces the parallel clause and no Outcomes line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const full = try build(arena, .{ .form = .oracle });
    const none = try build(arena, .{ .form = .oracle, .outcome = .empty });
    try testing.expect(std.mem.find(u8, full, ORDER) != null);
    try testing.expect(std.mem.endsWith(u8, full, "\n" ++ EXPECT));
    try testing.expect(std.mem.find(u8, none, ORDER) == null);
    try testing.expect(std.mem.find(u8, none, ORDER_FROM) != null);
    try testing.expect(std.mem.find(u8, none, EXPECT) == null);
    // Only those two pieces change the text.
    try testing.expectEqual(full.len - ORDER.len - 1 - EXPECT.len + ORDER_FROM.len, none.len);
}

test "codemode description: outcome pieces toggle revert, template, and guide precedence" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const base = try build(arena, .{ .form = .main, .outcome = .empty });
    try testing.expect(std.mem.find(u8, base, EXPECT) == null);
    try testing.expect(std.mem.find(u8, base, REVERT) == null);
    try testing.expect(std.mem.find(u8, base, TPL) == null);

    // Non-description outcome pieces leave the description unchanged.
    const unchanged = try build(arena, .{
        .form = .main,
        .outcome = .init(.{
            .ctx = true,
            .pass = true,
            .dedupe = true,
            .@"resume" = true,
            .composite = true,
        }),
    });
    try testing.expectEqualStrings(base, unchanged);

    const all = try build(arena, .{
        .form = .subagent,
        .report = true,
        .outcome = .initMany(&.{ .order, .expect, .revert, .tpl }),
    });
    const expect_pos = std.mem.find(u8, all, EXPECT) orelse return error.TestExpectedSubstring;
    const revert_pos = std.mem.find(u8, all, REVERT) orelse return error.TestExpectedSubstring;
    const tpl_pos = std.mem.find(u8, all, TPL) orelse return error.TestExpectedSubstring;
    try testing.expect(expect_pos < revert_pos and revert_pos < tpl_pos);

    // With guide on, the guide provides the template after an edit instead of TPL.
    const with_guide = try build(arena, .{
        .form = .subagent,
        .report = true,
        .outcome = .initMany(&.{ .order, .expect, .revert, .tpl, .guide }),
    });
    try testing.expect(std.mem.find(u8, with_guide, EXPECT) != null);
    try testing.expect(std.mem.find(u8, with_guide, REVERT) != null);
    try testing.expect(std.mem.find(u8, with_guide, TPL) == null);
    const last_nl = std.mem.findScalarLast(u8, all, '\n') orelse return error.TestExpectedSubstring;
    try testing.expectEqualStrings(all[0..last_nl], with_guide);
}

test "codemode description: the project lines are the codemode strings of .ymir/notes.json" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // No file: none.
    try testing.expectEqual(@as(usize, 0), (try project_lines(arena, testing.io, root)).len);
    try tmp.dir.createDirPath(testing.io, ".ymir");
    // Not JSON: none.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = NOTES_FILE, .data = "{codemode:" });
    try testing.expectEqual(@as(usize, 0), (try project_lines(arena, testing.io, root)).len);
    // An entry that is not a non-empty string is skipped; the other keys do not count.
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = NOTES_FILE,
            .data = "{\"focus\":[\"docs\"],\"codemode\":[\"a -> b{}\",3,\"\",\"c -> d{}\"]}",
        },
    );
    const lines = try project_lines(arena, testing.io, root);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("a -> b{}", lines[0]);
    try testing.expectEqualStrings("c -> d{}", lines[1]);
}

test "orch-flow: codemode description names inline=true and deliver once" {
    try testing.expect(std.mem.find(u8, TAIL, "inline=true") != null);
    try testing.expect(std.mem.find(u8, TAIL, "deliver{") != null);
}

test "codemode description: inline interpreter clause, accept field, and catalog gating" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const main = try build(arena, .{ .form = .main });
    try testing.expect(
        std.mem.find(u8, main, "inline interpreter one-liners are blocked in bash") != null,
    );
    try testing.expect(std.mem.find(u8, main, "accept={\"<check>\"}") != null);
    try testing.expect(std.mem.find(u8, main, DELEGATE) != null);
    try testing.expect(std.mem.find(u8, main, "subagent.code") != null);

    const ps = try build(arena, .{ .form = .main, .powershell = true });
    try testing.expect(
        std.mem.find(u8, ps, "inline interpreter one-liners are blocked in powershell") != null,
    );

    // Subagents, oracles, and main runs without subagent in catalog omit delegation docs.
    for ([_]Options{
        .{ .form = .subagent },
        .{ .form = .subagent, .report = true },
        .{ .form = .oracle },
        .{ .form = .main, .subagent_available = false, .commitment_available = false },
    }) |opts| {
        const text = try build(arena, opts);
        try testing.expect(std.mem.find(u8, text, DELEGATE) == null);
        try testing.expect(std.mem.find(u8, text, "subagent.code") == null);
        try testing.expect(std.mem.find(u8, text, "subagent.list") == null);
        try testing.expect(std.mem.find(u8, text, "workflow.start") == null);
        try testing.expect(std.mem.find(u8, text, "commitment") == null);
        try testing.expect(std.mem.find(u8, text, "done{status=") != null);
        try testing.expect(std.ascii.findIgnoreCase(text, "subagent") == null);
    }
}
