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
    "Bounded Lua 5.4 over Ymir bare globals. Native permissions and validation still apply; " ++
    "this is not a transaction and completed effects are not rolled back.\n" ++
    "Calls: call built-ins directly as bare globals (read{}, edit{}, write{}, grep{}, " ++
    "query{}, lsp{}, git{}, pr{}, issue{}, run{}, http{}, help(), recipe, continue{}, " ++
    "mcp.<server>.<tool>{}). Pass {structured=true} as a second arg where a text-default " ++
    "call returns tool-specific data, not a universal wrapper. Read: {path,first,last,total," ++
    "lines}; symbol/outline/region read: {path,items={{name,first,last,path?}}} (no " ++
    "top-level lines/text). A wrong field is named with the valid fields. help(\"topic\"), " ++
    "signature(name), contract(name): live search over built-ins, connected " ++
    "mcp.<server>.<tool>{}, recipes, glossary, and rules.\n" ++
    "  tests{packages?, names?, seconds?} -> r; text(r.text) prints the counts, each failure " ++
    "with its code, leaks and cache notes. Fields (r.ok, r.passed, r.ran, r.cached, r.failed, " ++
    "r.failures, r.leaks, r.log) are for decisions in the script.\n" ++
    "  Call globals directly";
/// The call-order clause of the head without the `order` piece.
pub const ORDER_FROM = "; independent calls already run in parallel, and a value is awaited " ++
    "only when the code uses it.";
/// The `order` piece: the explicit call order, in place of `ORDER_FROM`.
pub const ORDER = ". Script order: reads (query, read, grep, lsp, git, pr, issue, db) " ++
    "may start early; edits, run, checks, tests, http and MCP wait and stop after an error.";

/// The head from the failures paragraph to the exploration lines.
const HEAD_FAILURES =
    "\n" ++
    "Failures: syntax errors run no code; pcall catches the error, not its effects; catch " ++
    "independent read-only misses with pcall; never replay earlier writes. Plain run{} nonzero " ++
    "exits raise; structured run{} nonzero exits return ok=false/exit without raising, but " ++
    "admission/refusal still raises. check/tests/headless can return diagnostics/test failures " ++
    "without raising: inspect results before dependent actions.\n" ++
    "Output: intermediate results are not printed automatically; emit with text(v) or return " ++
    "v. check returns ok, report, items: emit report, not only ok. Keep failures, " ++
    "completeness flags and log paths. Process structured data in Lua; a truncated preview " ++
    "is not complete JSON; never repeat effects to recover output.\n\n" ++
    "Workflow: query{} / grep{} -> read{} -> edit{} -> check{}.\n" ++
    "  Files: read{path, lines?={a,b}|{{a,b}}, offset?, limit?, whole?, json?, jsonl?, " ++
    "tail?, match?, region?, symbol?, symbols?, outline?, full?, paths?, qid?} (read{path} " ++
    "reads the whole file up to 800 lines by default; use lines={a,b} only for large files; " ++
    "unified options return a text-printable table); " ++
    "edit{path, lines={a,b}, replace=...} | edit{path, line=N, before|after=...} | " ++
    "edit{path, edits={{lines={a,b}, replace=...}, {line=N, before|after=...}}} and " ++
    "multi-file edit{glob|paths|qid, find, with, regex?, kinds?, steps?, expect?}; " ++
    "write{path, content|append}. Positional edits use inclusive line numbers from read{}; " ++
    "edits validates ordered edits before writing that file.\n" ++
    "  Query: query{from=..., path?, where?, select?, agg?, group?, order?, limit?, format?} " ++
    "-> {rows,count,more,qid,text}. Tables: Repo/AST (files, symbols, calls, strings, " ++
    "comments, imports, refs, headings, code_blocks, links, pairs, ast), Files (json, " ++
    "jsonl, sections, zon, toml, csv, env), Graph (imports, callers), Git (commits, diff, " ++
    "hunks, blame, status, branches, git_coupled, git_churn, symbol_history), Obs (logs, " ++
    "procs, diagnostics), Ymir (runs, events, mail, messages, plans, steps, criteria, " ++
    "entries, lessons, settings), SQLite (db=). Pipe/page: continue=r.qid, from=r.qid, " ++
    "to=\"...\", paths=r.qid, recall=r.qid; contract(\"query\")";
/// Appended to the Query line only when the agent can delegate (`subagent.code`).
pub const SCOUT_CLONE_HANDOFF =
    "; handoff: subagent.code{task=..., accept={\"<check>\"}, query={{clone=r.qid}}}";
/// Only when an LSP server covers a project file type.
pub const LSP_LINE =
    "  lsp{action=\"definition\"|\"references\"|\"hover\"|\"symbols\"|\"diagnostics\", path?, " ++
    "symbol?, line?, column?, query?}. LSP definition/references need a file path, not a " ++
    "folder.\n";
/// Only when a tree-sitter grammar covers a project file type.
pub const TS_LINE =
    "  Structure: read{path=\"src/a.c\",outline=true|region={line=12}|symbols={\"A\",\"B\"}}; " ++
    "query{from=\"refs\",path=\"src\",where={name=\"old_name\"}}; " ++
    "grep{pattern=\"no such file\",regex=false,path=\"src\"}.\n";
/// The head from the search line to the end of the `Helpers (` line.
const HEAD_SEARCH =
    "  Search: grep{pattern?|patterns?, path?, glob?, regex?, literal?, limit?, context?, " ++
    "expand?, body?} -> {rows,paths,qid,text} (pipes to read/edit via paths=r.qid; omit " ++
    "pattern to list files). context=N adds N lines around each hit; " ++
    "expand=\"definition\" adds the signature of the definition a hit is in; body=true returns " ++
    "those definitions whole, in the same call. With context, expand or body the result is " ++
    "text (no qid).\n" ++
    "  Repo & Forge: git{rev?,base?,range?,staged?,hunks?,paths?,names?,log?,show=\"REV:PATH\"," ++
    "blame={path,from?,to?}} -> text (e.g. git{staged=true,hunks=true}); typed verbs " ++
    "git.status|diff|log|show|blame|branches|tags|stashes|add|commit|switch|branch|tag|stash|" ++
    "merge|rebase|cherry_pick|restore|reset|fetch|pull|push|rev_parse|rm|mv -> " ++
    "{ok,exit,text,...} (signature(\"git\")). " ++
    "pr{} / pr.<verb>{} (get,list,search,create,edit,close,reopen,merge,diff,files,checks," ++
    "comments,comment,review_comments,reply,edit_comment,review; signature(\"pr.<verb>\")); " ++
    "issue{} / issue.<verb>{} (get,list,search,create,edit,close,reopen,comments,comment," ++
    "edit_comment; signature(\"issue.<verb>\")). " ++
    "lessons{about?, file?, symbol?, topic?, limit?} returns text; " ++
    "lesson{topic, title?, symptom, cause, fix, cites?}; " ++
    "skill{load|select|drop|deselect=\"name\"}.\n" ++
    "  Run, HTTP, MCP & Discovery: run{cmd=..., argv?, timeout?, background?, job?, wait?} " ++
    "(native fast-path for unambiguous reads; shell fallback for builds/tests/scripts; " ++
    "{structured=true} -> {ok,exit,text,tail,spill,ms,timed_out,job,state}). " ++
    "http{method?, url, headers?, body?, auth?, credential_bindings?} (vault-backed HTTPS " ++
    "with response redaction). mcp.<server>.<tool>{...} calls MCP endpoints. help(\"...\") " ++
    "searches built-ins, MCP tools, recipes, glossary, and rules; recipe.list|save|load|run. " ++
    "continue{run=\"rN\"} (sole statement) resumes paused wait scripts with locals intact; " ++
    "resume{run=\"rN\", edit?, lines?|line?, replace?|before?|after?} patches failed kept " ++
    "scripts.\n\n" ++
    "Combos:\n" ++
    "Read files & ranges: text(read{path=\"src/a.c\"}); " ++
    "text(read{path=\"src/b.c\",lines={{10,40},{90,120}}})\n" ++
    "Pipeline (symbols->callers->git_churn): local s=query{from=\"symbols\",path=\"src\"," ++
    "where={name=\"send\"}}; local c=query{from=s.qid,to=\"callers\",callee=\"send\"}; " ++
    "text(query{from=c.qid,to=\"git_churn\",window=50})\n" ++
    "Grep->read: local g=grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
    "text(read{paths=g.qid})\n" ++
    "Structured files (json/zon/toml/sections): text(query{from=\"json\",path=\"config\"," ++
    "where={key=\"port\"}})\n" ++
    "Explore+edit+check: local q=query{from=\"symbols\",path=\"src\",where={name=\"foo\"}}; " ++
    "local p=q.rows[1].path; text(read{path=p,symbol=\"foo\"}); claim{paths={p}}; " ++
    "edit{path=p,lines={a,b},replace=\"...\"}; local ok,r=check{paths={p}}; text(r)\n" ++
    "Edit and check: local p=\"src/a.c\"; claim{paths={p}}; " ++
    "edit{path=p,edits={{lines={10,30},replace=\"...\"}," ++
    "{line=50,after=\"...\"}}}; local ok,report=check{paths={p}}; text(report); " ++
    "if not ok then return end; text(run{cmd=\"<test>\"})\n" ++
    "Small projection: local r=query{from=\"refs\",path=\"src\",where={name=\"main\"}}; " ++
    "text(pick(r,{\"path\",\"line\"}))\n" ++
    "Refactor: text(edit{glob=\"src/**/*.c\",steps={{find=[=[\\bold_name\\b]=]," ++
    "with=\"new_name\",regex=true,kinds={\"code\"}},{insert=\"#include <new.h>\"," ++
    "after=\"^[#]include \",last=true}}})\n" ++
    "Repo state: text(git{})\n\n" ++
    "Shell to codemode (run{} stays for builds and project scripts; " ++
    "inline interpreter one-liners are blocked in run{}, use Lua):\n" ++
    "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
    "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total\n" ++
    "  rg/grep/find/ls/jq/git -> grep{...}, query{from=\"refs\"|\"files\"|\"json\"|" ++
    "\"commits\"|\"diff\"|\"blame\",...}, git{}; sqlite3 -> query{db=\"F\",from=\"...\"}; " ++
    "transcript{id=\"ID\", last?, grep?, role?, tool?}.\n" ++
    "  Logs/procs: read{path=\"run.log\",tail=30,match=\"ERROR\"}; " ++
    "wait_for{path=\"run.log\",match=\"EXIT\",seconds=120}; procs{match=\"X\",regex?}.\n" ++
    "  Bg: local j=run({cmd=\"sleep 9; make\",background=true}," ++
    "{structured=true}).job; ...; local r=run({job=j,wait=120}," ++
    "{structured=true}). Foreground run: 120s (timeout=N).\n" ++
    "  Checks/tests: steps{filters={\"name\"}, base?=\"main\"} (or steps{{name,command}}; " ++
    "pass checks=\"from_run\" to done{}); tests{packages={\"pkg\"}}.\n" ++
    "  Bulk: preview paths/counts; use expect=N justified by scope, not copied from total, " ++
    "instead of dry=true.\n\nLua:\n" ++
    "  Strings: long brackets, as in [=[a\\.b]=]; text containing ]=] needs [==[...]==]. " ++
    "re.* takes regex (RE2-like, no lookaround/backrefs); string.* takes Lua patterns; " ++
    "fmt is string.format. No io/os/require/setmetatable; use string.lines(s), json.encode, " ++
    "store/load.\n" ++
    "  Syntax: ipairs/pairs, for l in string.lines(s) do (1 val), #t, .. (tostring for " ++
    "bool/nil), nil, local a,b=f(); field inside call: text(f(x).text).\n" ++
    "Helpers (\"-> a, b\": multi-return): query, grep, read, edit, write, run, git, pr, " ++
    "issue, http, help, recipe, continue, resume, lsp, pick, check, claim, search, " ++
    "stacks, wait_for, procs, me(), parent(), siblings(), db, transcript{id, last?, grep?}.";
/// The head with every optional line and the parallel-calls clause.
pub const DESC_HEAD =
    HEAD_CALLS ++ ORDER_FROM ++ HEAD_FAILURES ++ SCOUT_CLONE_HANDOFF ++ ".\n" ++ LSP_LINE ++
    TS_LINE ++ HEAD_SEARCH;

/// Main sessions and orchestrators only: an agent that cannot plan does not get it. It starts
/// with a line break: DESC_HEAD ends without one, and DESC_TAIL starts with one.
pub const DELEGATE =
    "\nIsolate edits in subagent.code{} (managed worktree; no manual git worktree add).\n" ++
    "GitHub auto-hydration: subagent.fix{issue=\"#N\"}, subagent.fix{pr=\"#N\"}, or " ++
    "subagent.code{fix=\"#N\"} hydrate issue/PR details, checks, and comments automatically.\n" ++
    "Handoff: local r=query{from=\"symbols\",path=\"src\",where={name=\"send\"}}; " ++
    "text(subagent.code{task=[=[<goal, scope, check, report>]=]," ++
    "name=\"<2-5 words>\",accept={\"<check>\"},query={{clone=r.qid}}})\n" ++
    "Multi-step/fan-out: workflow.start{name=\"<saved-or-native>\", args={...}} or " ++
    "workflow.start{code=[=[...]=], args={...}}.\n" ++
    "No qid: name the target files in the task; query_skip=\"<why>\" only without " ++
    "checkout source. Use pushed mail; wait only when blocked or asked; no polling.";
pub const TAIL =
    "\n" ++
    "Coordination (implicit run/plan/step/parent): plan{step=N,state=?,brief=?}; plan{}. " ++
    "subagent.code|fix|investigate|design|docs|review{of=}|eval{of=}|summarize{of=}|" ++
    "specialist{name=} -> {run,role,text} (inline=true: checklist+schema); " ++
    "subagent.list|status{id}|msg|cancel{id}|wait{ids}|handoff{id}|cleanup.\n" ++
    "workflow.start (main: async)|run (orchestrator)|resume|patch; inline=true: deliver{} " ++
    "ends each stage (signature(\"workflow\")).\n" ++
    "MUST end work with done{status=\"pass\", summary=\"...\"} (or \"issues\"|\"blocked\"; " ++
    "host fills checks, red_green, git, not_checked). " ++
    "MUST end inline stage with deliver{status=\"pass\", summary=\"...\"} " ++
    "(verb optional when 1 stage is open; host fills checks, git, not_checked).\n" ++
    "msg{to?=parent,text,call?,reply?,urgent?} (ended child: resumes); wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; agent.orchestrator{goal,accept},
    ++ " agent.oracle{question,handoff}, agent.summarize{of}, agent.status{}, " ++
    "decisions, ask_user; checkpoint/rewind act after script.";
/// Tail for subagents, oracles, and restricted runs without subagent delegation in their catalog.
pub const SUBAGENT_TAIL =
    "\n" ++
    "Coordination (implicit run/plan/step/parent): plan{step=N,state=?,brief=?}; plan{}. " ++
    "MUST end work with done{status=\"pass\", summary=\"...\"} (or \"issues\"|\"blocked\"; " ++
    "host fills checks, red_green, git, not_checked). " ++
    "msg{to?=parent,text,call?,reply?,urgent?}; wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; decisions, ask_user;
    ++ " checkpoint/rewind act after script.";
/// The end of the `Helpers (` line for a subagent that must file a report.
pub const REPORT_HELPER = " Last: MUST call done{status=\"pass\", summary=\"...\"} " ++
    "(or \"issues\"|\"blocked\"; host fills checks, red_green, git, not_checked).";

/// The head of the project's own lines (`.ymir/notes.json`, key `codemode`).
pub const PROJECT_HEAD = "\nShell to codemode in this project:";

/// The `expect` piece, before the other outcome lines.
pub const EXPECT = "Outcomes: every call and helper takes expect=\"ok\" (default), \"fail\" or " ++
    "\"any\". A failure the script does not read (r.ok, r.exit, check's ok) stops the run " ++
    "before the next call with effects; reads still run. A read that raises stops only the " ++
    "calls with effects after it and the statements that use its value: the other reads " ++
    "still run. Any other uncaught error stops the whole script. Give a read that can miss " ++
    "expect=\"any\". expect=\"fail\" or \"any\" gives a raising call's error as its value. A " ++
    "call with always=true runs even after a stop (a restore).";

const REVERT = "Undo: local e=edit({...},{structured=true}) ... e:revert(); or local " ++
    "m=mark{paths?={...}} ... revert(m) (every change since the mark, in reverse order). " ++
    "Hash-checked: a file changed by someone else is a conflict; created files are removed; " ++
    "no git needed. A restore after a failure: revert{m, always=true}.";

const TPL = "One call: verify, and in the same script read the failing lines if it fails: " ++
    "local r=tests{...}; if not r.ok then <read the failure ranges with lines={a,b}> end";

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
            "Positional edits use inclusive line numbers from read{};",
            "Build old from the exact file bytes (including tabs and spaces), " ++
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
            "  Search: grep{pattern?|patterns?, path?, glob?, regex?, literal?, limit?, " ++
                "context?, expand?, body?} -> {rows,paths,qid,text}",
            "  Search (a count, a file list, or a pattern in a known file; an unknown place " ++
                "goes to query{}): grep{pattern?|patterns?, path?, glob?, regex?, literal?, " ++
                "limit?, context?, expand?, body?} -> {rows,paths,qid,text}",
        ),
        .shell_pairs => try append_variant(
            &out,
            arena,
            HEAD_SEARCH,
            "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
                "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total",
            "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
                "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total; " ++
                "grep/rg -> grep{} or query{from=\"refs\",path=\"src\",where={name=\"X\"}}; " ++
                "find/ls -> grep{path=\"src\",glob=\"*.c\"}; git log/diff/show -> git{}",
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
            .{ "sleep 9; make", "Start-Sleep -Seconds 9; make" },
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
        "call built-ins directly as bare globals",
        "returns tool-specific data, not a universal wrapper",
        "symbol/outline/region read: {path,items=",
        "no top-level lines/text",
        "LSP definition/references need a file path, not a folder",
        "A wrong field is named with the valid fields",
        "syntax errors run no code",
        "pcall catches the error, not its effects",
        "independent calls already run in parallel",
        "intermediate results are not printed automatically",
        "Keep failures, completeness flags and log paths",
        "a truncated preview is not complete JSON",
        "never repeat effects to recover output",
        "structured run{} nonzero exits return ok=false/exit without raising, " ++
            "but admission/refusal still raises",
        "check/tests/headless can return diagnostics/test failures without " ++
            "raising: inspect results before dependent actions",
        "check returns ok, report, items: emit report, not only ok",
        "Positional edits use inclusive line numbers from read{};",
        "catch independent read-only misses with pcall; never replay earlier " ++
            "writes",
        "read{path, lines?={a,b}|{{a,b}}, offset?, limit?, whole?, json?, jsonl?, " ++
            "tail?, match?, region?, symbol?, symbols?, outline?, full?, paths?, qid?}",
        "multi-file edit{glob|paths|qid, find, with, regex?, kinds?, steps?, expect?}",
        "write{path, content|append}",
        "grep{pattern?|patterns?, path?, glob?, regex?, literal?, limit?, context?, expand?, " ++
            "body?} -> {rows,paths,qid,text}",
        "body=true returns those definitions whole, in the same call",
        "run{cmd=..., argv?, timeout?, background?, job?, wait?}",
        "http{method?, url, headers?, body?, auth?, credential_bindings?}",
        "mcp.<server>.<tool>{...}",
        "help(\"...\") searches built-ins, MCP tools, recipes, glossary, and rules",
        "recipe.list|save|load|run",
        "continue{run=\"rN\"} (sole statement) resumes paused wait scripts with locals intact",
        "tests{packages?, names?, seconds?} -> r; text(r.text) prints the " ++
            "counts, each failure with its code, leaks and cache notes. Fields " ++
            "(r.ok, r.passed, r.ran, r.cached, r.failed, r.failures, r.leaks, " ++
            "r.log) are for decisions in the script.",
        "lsp{action=\"definition\"|\"references\"|\"hover\"|\"symbols\"|\"diagnost" ++
            "ics\", path?, symbol?, line?, column?, query?}",
        "lessons{about?, file?, symbol?, topic?, limit?} returns text; " ++
            "lesson{topic, title?, symptom, cause, fix, cites?}",
        "long brackets, as in [=[a\\.b]=]",
        "git{staged=true,hunks=true}",
        "git.status|diff|log|show|blame|branches|tags|stashes|add|commit|switch|branch|" ++
            "tag|stash|merge|rebase|cherry_pick|restore|reset|fetch|pull|push|rev_parse|rm|mv",
        "pr{} / pr.<verb>{}",
        "issue{} / issue.<verb>{}",
        "text containing ]=] needs [==[...]==]",
        "text(pick(r,{\"path\",\"line\"}))",
        "edits validates ordered edits before writing that file",
        "dry=true",
        "expect=N justified by scope, not copied from total",
        "\nHelpers (",
    }) |contract| try reference_contains_text(head, contract);
    for ([_][]const u8{
        "plan{step",
        "subagent.code",
        "done{status",
        "msg{to",
        "subagent.list|status{id}|msg|cancel{id}|wait{ids}|handoff{id}|cleanup",
        "wait{mail=true}",
    }) |form| try reference_contains_text(TAIL, form);
    try testing.expect(std.mem.find(u8, DELEGATE, "subagent.fix{issue=\"#N\"}") != null);
    try testing.expect(std.mem.find(u8, DELEGATE, "subagent.code{fix=\"#N\"}") != null);
    for ([_][]const u8{
        "tools.",
    }) |forbidden| {
        try testing.expect(std.mem.find(u8, head, forbidden) == null);
        try testing.expect(std.mem.find(u8, TAIL, forbidden) == null);
        try testing.expect(std.mem.find(u8, SUBAGENT_TAIL, forbidden) == null);
        try testing.expect(std.mem.find(u8, DELEGATE, forbidden) == null);
    }
    try testing.expect(std.mem.find(u8, head, "a failure raises (a bash exit other than 0 too)") ==
        null);
    try testing.expect(std.mem.find(u8, head, "git diff --cached") == null);
    try testing.expect(std.mem.find(u8, head, "git commit/merge") == null);
}

/// The fixed project of the form tests: two project lines, a tree-sitter grammar, no LSP server.
const PROJECT_LINES = [_][]const u8{
    "zig build check -> check{}",
    \\rg PATTERN src -> grep{pattern="PATTERN",path="src"}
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

test "codemode description: DELEGATE names workflow.start{name=" {
    try testing.expect(std.mem.find(u8, DELEGATE, "workflow.start{name=") != null);
}

test "codemode description: inline interpreter clause, accept field, and catalog gating" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const main = try build(arena, .{ .form = .main });
    try testing.expect(
        std.mem.find(u8, main, "inline interpreter one-liners are blocked in run{}") != null,
    );
    try testing.expect(std.mem.find(u8, main, "accept={\"<check>\"}") != null);
    try testing.expect(std.mem.find(u8, main, DELEGATE) != null);
    try testing.expect(std.mem.find(u8, main, "subagent.code") != null);

    const ps = try build(arena, .{ .form = .main, .powershell = true });
    try testing.expect(
        std.mem.find(u8, ps, "inline interpreter one-liners are blocked in run{}") != null,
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

test "codemode description: Combos read example shows several files and ranges in one call" {
    try testing.expect(std.mem.find(
        u8,
        HEAD_SEARCH,
        "Read files & ranges: text(read{path=\"src/a.c\"}); " ++
            "text(read{path=\"src/b.c\",lines={{10,40},{90,120}}})",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_FAILURES,
        "edit{path, lines={a,b}, replace=...} | edit{path, line=N, before|after=...}",
    ) != null);
    try testing.expect(std.mem.find(u8, HEAD_FAILURES, "edit{path, old") == null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_FAILURES,
        "read{path} reads the whole file up to 800 lines by default; " ++
            "use lines={a,b} only for large files",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_SEARCH,
        "edit{path=p,lines={a,b},replace=\"...\"}",
    ) != null);
    try testing.expect(std.mem.find(u8, HEAD_SEARCH, "old=...,new=...") == null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_SEARCH,
        "edit{path=p,edits={{lines={10,30},replace=\"...\"},{line=50,after=\"...\"}}}",
    ) != null);
}

test "codemode description: done{} line shows minimal MUST form in main and subagent" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const want = "MUST end work with done{status=\"pass\", summary=\"...\"} " ++
        "(or \"issues\"|\"blocked\"; host fills checks, red_green, git, not_checked).";
    const want_report = "Last: MUST call done{status=\"pass\", summary=\"...\"} " ++
        "(or \"issues\"|\"blocked\"; host fills checks, red_green, git, not_checked).";
    try testing.expect(std.mem.find(u8, TAIL, want) != null);
    try testing.expect(std.mem.find(u8, SUBAGENT_TAIL, want) != null);
    try testing.expect(std.mem.find(u8, REPORT_HELPER, want_report) != null);
    try testing.expect(std.mem.findScalar(u8, REPORT_HELPER, '\n') == null);

    const main_text = try build(arena, .{ .form = .main });
    const sub_text = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.find(u8, main_text, want) != null);
    try testing.expect(std.mem.find(u8, sub_text, want) != null);
    try testing.expect(std.mem.find(u8, sub_text, want_report) != null);
}

test "codemode description: deliver{} line shows minimal MUST form in main TAIL" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const want = "MUST end inline stage with deliver{status=\"pass\", summary=\"...\"} " ++
        "(verb optional when 1 stage is open; host fills checks, git, not_checked).";
    try testing.expect(std.mem.find(u8, TAIL, want) != null);
    try testing.expect(std.mem.find(u8, SUBAGENT_TAIL, want) == null);

    const main_text = try build(arena, .{ .form = .main });
    const sub_text = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.find(u8, main_text, want) != null);
    try testing.expect(std.mem.find(u8, sub_text, want) == null);
}
