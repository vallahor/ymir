//! Static codemode tool description prose, examples, and help/workflow guides.
//! Pure data. The native workflow names and `args` lines come from `NativeWorkflow`, so a new
//! workflow cannot be absent from a prompt or a help text.

const std = @import("std");
const run_module = @import("../subagent/run.zig");
const NativeWorkflow = run_module.NativeWorkflow;
pub const TaskKind = run_module.TaskKind;

/// Closed profile selecting tailored `done{}` examples for agents that finish with `done{}`.
/// Never shown to `main`, `oracle`, or non-reporting subagents.
pub const DoneProfile = union(enum) {
    generic,
    orchestrator,
    task: TaskKind,
};

/// Shared `done{}` validation rules shown across reporting profiles so pass/issues/checks
/// refusals never surprise an agent.
const DONE_CHECKS_RULE =
    "a pass of a run that changed files needs at least 1 check with exit 0, and status=\"pass\" " ++
    "fails if any recorded check/tests/run exited non-zero: pass explicit passing " ++
    "checks={{cmd=\"...\", exit=0}} if an earlier or unrelated command failed, else use " ++
    "status=\"issues\"; issues={\"...\"} and not_checked={\"...\"} take plain string lists " ++
    "(never tables).";
/// Concise copy-ready `done{}` examples for agents that must finish with `done{}`.
pub fn done_guidance(profile: DoneProfile) []const u8 {
    return switch (profile) {
        .generic => "End work with done{} in codemode (flat top-level fields, never " ++
            "result={...}; host auto-fills checks, red_green, git, not_checked):\n" ++
            "  -- pass: done{status=\"pass\", summary=\"what changed and verified\"}\n" ++
            "  -- issues/blocked: done{status=\"issues\", summary=\"...\", issues={\"...\"}, " ++
            "not_checked={\"...\"}} | done{status=\"blocked\", summary=\"what stops you and " ++
            "what you need\"}\n" ++
            "  -- rules: " ++ DONE_CHECKS_RULE,
        .orchestrator => "End work with done{} in codemode after all children finish " ++
            "(flat top-level fields, never result={...}; host auto-fills checks, red_green, " ++
            "git, not_checked):\n" ++
            "  -- pass: done{status=\"pass\", summary=\"slices merged, verdicts, checks\"}\n" ++
            "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
            "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
            "summary=\"what stops you and what you need\"}\n" ++
            "  -- rules: " ++ DONE_CHECKS_RULE,
        .task => |kind| switch (kind) {
            .code, .integrate, .docs => "End work with done{} in codemode (flat top-level " ++
                "fields, never result={...}; host auto-fills checks, red_green, git, " ++
                "not_checked):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"implemented X; verified Y\"}\n" ++
                "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
                "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
                "summary=\"what stops you and what you need\"}\n" ++
                "  -- rules: " ++ DONE_CHECKS_RULE,
            .fix => "End work with done{} in codemode (flat top-level fields, never " ++
                "result={...}; host auto-fills checks, git, not_checked):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"fixed X\", cause=\"root cause\", " ++
                "red_green={\"<test name>\"}, checks={{cmd=\"...\", exit=0}}} " ++
                "(red_green needs tests{names={...}} red before fix & green after, or " ++
                "red_green_verify=true; else status=\"issues\")\n" ++
                "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
                "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
                "summary=\"what stops you and what you need\"}\n" ++
                "  -- rules: " ++ DONE_CHECKS_RULE,
            .review => "End review with done{} in codemode (never plain text alone; flat " ++
                "top-level fields, never result={...}; always include " ++
                "verdict=\"approve\"|\"changes\"; host auto-fills recorded checks):\n" ++
                "  -- approve: done{status=\"pass\", verdict=\"approve\", " ++
                "summary=\"verified diff; no blockers\", " ++
                "notes={{text=\"...\", owner=\"reviewer\"}}}\n" ++
                "  -- changes: done{status=\"pass\", verdict=\"changes\", " ++
                "summary=\"1 blocker\", " ++
                "blockers={{path=\"src/a.zig\", line=12, why=\"...\"}}}\n" ++
                "  -- issues (when a check exited non-zero): done{status=\"issues\", " ++
                "verdict=\"approve\"|\"changes\", summary=\"...\", issues={\"...\"}, " ++
                "not_checked={\"...\"}}\n" ++
                "  -- blocked: done{status=\"blocked\", summary=\"what stopped the review\"}\n" ++
                "  -- rules: " ++ DONE_CHECKS_RULE,
            .investigate => "End work with done{} in codemode (flat top-level fields, " ++
                "never result={...}; host auto-fills recorded checks):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"short answer\", " ++
                "answer=\"full answer\", " ++
                "findings={{path=\"src/a.zig\", line=12, claim=\"...\", evidence=\"...\"}}}\n" ++
                "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
                "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
                "summary=\"what stops you\"}\n" ++
                "  -- rules: " ++ DONE_CHECKS_RULE,
            .design => "End work with done{} in codemode (flat top-level fields, " ++
                "never result={...}; host auto-fills recorded checks):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"wrote design doc\", " ++
                "doc_path=\"docs/x.md\", " ++
                "slices={{title=\"slice 1\", accept=\"check passes\", " ++
                "files={\"src/a.zig\"}}}}\n" ++
                "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
                "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
                "summary=\"what stops you\"}\n" ++
                "  -- rules: " ++ DONE_CHECKS_RULE,
            .eval => "End eval with done{} in codemode (never plain text alone; flat " ++
                "top-level fields, never result={...}; always include " ++
                "verdict=\"pass\"|\"fail\" and criteria):\n" ++
                "  -- pass: done{status=\"pass\", verdict=\"pass\", " ++
                "summary=\"all criteria met\", " ++
                "criteria={{text=\"criterion 1\", verdict=\"pass\", " ++
                "evidence={cmd=\"...\"}}}}\n" ++
                "  -- fail: done{status=\"pass\", verdict=\"fail\", " ++
                "summary=\"1 criterion failed\", " ++
                "criteria={{text=\"criterion 1\", verdict=\"fail\", " ++
                "evidence={path=\"src/a.zig\", line=12}}}, " ++
                "rework={{criterion=\"1\", hint=\"...\"}}\n" ++
                "  -- issues/blocked: done{status=\"issues\", verdict=\"fail\", summary=\"...\", " ++
                "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
                "summary=\"what stopped eval\"} (issues/not_checked take string lists)",
            .summarize => "End summary with done{} in codemode (flat top-level fields, " ++
                "never result={...}):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"...\", doing=\"...\", " ++
                "done_since={{item=\"...\", evidence=\"<item id>\"}}, blockers={}, " ++
                "decisions_needed={}, next={}, cursor=\"<cursor>\"}\n" ++
                "  -- blocked: done{status=\"blocked\", summary=\"what stopped summary\"}",
        },
    };
}
/// The end of bash's description while the preference is on, after a space: the choice is made
/// where bash is picked.
pub const BASH_PREFERENCE = "One command or project script; chains of grep, sed, cat, ls or git " ++
    "(;, &&, |) belong in codemode.";

/// The head up to the call-order clause.
const HEAD_CALLS_PRE =
    "Bounded Lua 5.4 over Ymir bare globals. Native permissions and validation still apply; " ++
    "this is not a transaction and completed effects are not rolled back.\n" ++
    "Calls: call built-ins directly as bare globals (read{}, ";
const HEAD_CALLS_POST =
    "grep{}, query{}, git{}, run{}, http{}, help(), continue{}, " ++
    "mcp.<server>.<tool>{}). IMPORTANT: {structured=true} as a second arg returns " ++
    "tool-specific fields, not a universal wrapper. Read returns {path,first,last,total," ++
    "lines}; symbol/outline/region read returns {path,items={{name,first,last,path?}}} (no " ++
    "top-level lines/text). A wrong field is named with the valid fields. help(\"topic\"), " ++
    "signature(name), contract(name): live search over built-ins, connected " ++
    "mcp.<server>.<tool>{}, glossary, and rules.\n" ++
    "  tests{packages?, names?, seconds?} -> r; text(r.text) prints the counts, each failure " ++
    "with its code, leaks and cache notes. Fields (r.ok, r.passed, r.ran, r.cached, r.failed, " ++
    "r.failures, r.leaks, r.log) are for decisions in the script.\n" ++
    "  Call globals directly";
pub const HEAD_CALLS = HEAD_CALLS_PRE ++ "edit{}, write{}, " ++ HEAD_CALLS_POST;
/// The call-order clause of the head without the `order` piece.
pub const ORDER_FROM = "; independent calls already run in parallel, and a value is awaited " ++
    "only when the code uses it.";

/// The head from the failures paragraph to the exploration lines.
const HEAD_FAILURES_TOP =
    "\n" ++
    "Failures: syntax errors run no code; pcall catches the error, not its effects; catch " ++
    "independent read-only misses with pcall. Plain run{} nonzero exits raise; structured " ++
    "run{} nonzero exits return ok=false/exit without raising, but admission/refusal still " ++
    "raises. check/tests/headless can return diagnostics/test failures without raising: " ++
    "inspect results before dependent actions.\n" ++
    "CRITICAL: never replay writes that already ran. MUST: after a stopped script, patch it " ++
    "with resume{run=\"rN\", ...}; after a paused wait, send continue{run=\"rN\"} alone.\n" ++
    "Output: IMPORTANT: nothing prints unless you text(...)/print(...) it or return it. " ++
    "check{paths?={...}} -> {ok, report, items, text}: emit r.text, not only r.ok. " ++
    "Keep failures, completeness flags and log paths. " ++
    "Process structured data in Lua; a truncated preview is not complete JSON; never repeat " ++
    "effects to recover output.\n\n";
/// The mental model and the first-choice tool per intent (edit roles).
const WHEN_RW =
    "Rule: name the exact spot, write only what changes; the tool infers the rest.\n" ++
    "When -> tool (why):\n" ++
    WHEN_READS ++
    "  change lines you read -> edit{path, lines={a,b}, replace=...} (no old text)\n" ++
    "  one change in many files -> edit{glob, steps={...}, expect=N} (one pass per file)\n" ++
    "  verify -> check{paths={p}} while editing; narrow tests{names={...}} at most once after " ++
    "the last edit (skip for docs/copy)\n" ++
    "  a script stopped -> resume{run=\"rN\", ...} (applied writes stay applied)\n";
const WHEN_READS =
    "  you know the files -> read{paths={...}} whole, in one script (one round trip)\n" ++
    "  you know a name -> query{from=\"symbols\"|\"refs\"|\"callers\"} (AST rows, no noise)\n" ++
    "  you know only text -> grep{pattern, body=true} (hits plus whole definitions)\n";
const FILES_READ =
    "  Files: MUST: put every read the next step needs in one script. read{path} returns the " ++
    "whole file up to 800 lines; read{paths={...}|paths=r.qid} 400 lines per file; use " ++
    "lines={a,b}|{{a,b},{c,d}} only past that. read{path, lines?, whole?, json?, jsonl?, " ++
    "tail?, match?, region?, symbol?, symbols?, outline?, paths?, qid?}; a re-read of an " ++
    "unchanged file returns \"unchanged since call N\" and only the new lines; unified " ++
    "options return a text-printable table";
const FILES_WRITE =
    ". MUST: after a read, edit by position: edit{path, lines={a,b}, replace=...} | " ++
    "edit{path, line=N, before|after=...} | edit{path, edits={{lines={a,b}, replace=...}, " ++
    "{line=N, before|after=...}}} (inclusive lines from read{}; validated before the file is " ++
    "written; edits={...} applies disjoint ranges bottom-up against the same snapshot, highest " ++
    "lines first). write{}, formatters (e.g. zig fmt), and any run{} command that modifies a " ++
    "file invalidate prior read{} snapshots: re-read target lines (read{path, lines={a,b}}) " ++
    "before edit{}, or pass seen=true|\"lint\" (e.g. edit{path=p, lines={a,b}, replace=..., " ++
    "seen=true}, top-level or per item) when lines come from fresh check/compiler/lint/diff " ++
    "output (applies to current disk lines without remapping). After an edit or check without " ++
    "re-reading, only lines before earlier edits keep their original numbers; re-read " ++
    "changed/later lines or pass seen=\"check\"|true with current lines. Multi-file: " ++
    "edit{glob|paths|qid, find, with, regex?, kinds?, steps?, expect?}; " ++
    "write{path, content|append}. Never guess unread lines.\n";
const QUERY_LINE =
    "  Query: query{from=..., path?, paths?, glob?, where?, select?, agg?, group?, order?, " ++
    "limit?, format?} -> {rows,count,more,qid,text}. Filter ops: where={col=val|{ne|" ++
    "contains|icontains|like|prefix|suffix|gt|gte|lt|lte|one_of|[\"in\"]|not_in|between|" ++
    "null|[\"not\"]=...}} (files: kind=\"dir\" lists folders; depth=1 lists direct entries; " ++
    "paths=d.qid lists their files). " ++
    "Tables: Repo/AST " ++
    "(files, symbols, calls, strings, comments, imports, refs, headings, code_blocks, links, " ++
    "pairs, ast), Files (json, jsonl, sections, zon, toml, csv, env), Graph (imports, callers), " ++
    "Git (commits, diff, hunks, blame, status, branches, git_coupled, git_churn, " ++
    "symbol_history), Obs (logs, procs, diagnostics), Ymir (runs, events, mail, messages, " ++
    "plans, steps, criteria, entries, lessons, settings, backlog, requests, reports, " ++
    "sessions), SQLite (db=). Pipe/page: " ++
    "continue=r.qid, from=r.qid, to=\"...\", paths=r.qid, recall=r.qid; contract(\"query\")";
pub const HEAD_FAILURES =
    HEAD_FAILURES_TOP ++ WHEN_RW ++ FILES_READ ++ FILES_WRITE ++ QUERY_LINE;
/// Appended to the Query line only when the agent can delegate (`subagent.code`).
pub const SCOUT_CLONE_HANDOFF =
    "; handoff: subagent.code{task=..., accept={\"<check>\"}, query={{clone=r.qid}}}";
/// Only when a tree-sitter grammar covers a project file type.
pub const TS_LINE =
    "  Structure: read{path=\"src/a.c\",outline=true|region={line=12}|symbols={\"A\",\"B\"}}; " ++
    "query{from=\"refs\",path=\"src\",where={name=\"old_name\"}}; " ++
    "grep{pattern=\"no such file\",regex=false,path=\"src\"}.\n";
/// The head from the search line to the end of the `Helpers (` line.
const SEARCH_PRE =
    "  Search: grep{pattern?|patterns?, path?, glob?, ext?, regex?, literal?, " ++
    "case?=\"smart\"|\"sensitive\"|\"insensitive\", count?, limit?, depth?, context?, " ++
    "expand?, body?} -> {rows,paths,qid,total,text} (pipes to ";
const SEARCH_POST =
    " via paths=r.qid; omit pattern to list files). context=N adds N lines around each hit; " ++
    "expand=\"definition\" adds the signature of the definition a hit is in; body=true returns " ++
    "those definitions whole, in the same call. With context, expand or body the result is " ++
    "text (no qid).\n" ++
    "  Repo & Forge: git{rev?,base?,range?,staged?,hunks?,paths?,names?,log?,show=\"REV:PATH\"," ++
    "blame={path,from?,to?},history={path,symbol,n?}} -> text (e.g. " ++
    "git{staged=true,hunks=true}); git{\"status\", \"--short\"} | git{args={...}, dir?} runs " ++
    "any git command with no shell -> {ok,exit,text,stdout,stderr} (signature(\"git\")). " ++
    "lessons{about?, file?, symbol?, topic?, limit?} returns text; " ++
    "lesson{topic, title?, symptom, cause, fix, cites?}; " ++
    "skill{load|select|drop|deselect=\"name\"}.\n" ++
    "  Run, HTTP, MCP & Discovery: run{cmd=..., argv?, timeout?, background?, job?, wait?} " ++
    "(native fast-path for unambiguous reads; shell fallback for builds/tests/scripts; " ++
    "{structured=true} -> {ok,exit,text,tail,spill,ms,timed_out,job,state}). " ++
    "http{method?, url, headers?, body?, auth?, credential_bindings?} (vault-backed HTTPS " ++
    "with response redaction). mcp.<server>.<tool>{...} calls MCP endpoints. help(\"...\") " ++
    "searches built-ins, MCP tools, glossary, and rules. " ++
    "continue{run=\"rN\"} (sole statement) resumes paused wait scripts with locals intact; " ++
    "resume{run=\"rN\", edit?, lines?|line?, replace?|before?|after?} patches failed kept " ++
    "scripts.\n\n" ++
    "Combos:\n" ++
    "Read files & ranges: text(read{path=\"src/a.c\"}); " ++
    "text(read{paths={\"src/a.c\",\"src/b.c\"}}); huge (>800 lines): " ++
    "text(read{path=\"src/b.c\",lines={{10,40},{90,120}}})\n" ++
    "Pipeline (symbols->callers->git_churn): local s=query{from=\"symbols\",path=\"src\"," ++
    "where={name=\"send\"}}; local c=query{from=s.qid,to=\"callers\",callee=\"send\"}; " ++
    "text(query{from=c.qid,to=\"git_churn\",window=50})\n" ++
    "Grep->read: local g=grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
    "text(read{paths=g.qid})\n" ++
    "Dirs->files: local d=query{from=\"files\",where={kind=\"dir\",path={prefix=\"src\"}}}; " ++
    "text(query{from=\"files\",paths=d.qid})\n" ++
    "Structured files (json/zon/toml/sections): text(query{from=\"json\",path=\"config\"," ++
    "where={key=\"port\"}})\n";
const COMBOS_WRITE_1 =
    "Explore+edit+check: local q=query{from=\"symbols\",path=\"src\",where={name=\"foo\"}}; " ++
    "local p=q.rows[1].path; text(read{path=p,symbol=\"foo\"}); " ++
    "edit{path=p,lines={a,b},replace=\"...\"}; text(check{paths={p}})\n" ++
    "Edit and check: local p=\"src/a.c\"; " ++
    "edit{path=p,edits={{lines={10,30},replace=\"...\"}," ++
    "{line=50,after=\"...\"}}}; local c=check{paths={p}}; text(c); " ++
    "if not c.ok then return end; text(run{cmd=\"<test>\"})\n" ++
    "Multi-file edit+check: edit{path=\"src/a.c\",lines={1,5},replace=\"...\"}; " ++
    "edit{path=\"src/b.c\",line=10,after=\"...\"}; " ++
    "text(check{paths={\"src/a.c\",\"src/b.c\"}})\n";
const COMBOS_MID =
    "Small projection: local r=query{from=\"refs\",path=\"src\",where={name=\"main\"}}; " ++
    "text(pick(r,{\"path\",\"line\"}))\n";
const COMBOS_WRITE_2 =
    "Refactor: text(edit{glob=\"src/**/*.c\",steps={{find=[=[\\bold_name\\b]=]," ++
    "with=\"new_name\",regex=true,kinds={\"code\"}},{insert=\"#include <new.h>\"," ++
    "after=\"^[#]include \",last=true}}})\n";
const SHELL_AND_LUA_PRE =
    "Repo state: text(git{})\n\n" ++
    "Shell to codemode (run{} stays for builds and project scripts; MUST: use Lua 5.4 + " ++
    "codemode for text, JSON, and data work -- never run inline python, node, ruby, perl, " ++
    "or any other non-Lua interpreter in run{}, blocked):\n" ++
    "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
    "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total\n" ++
    "  rg/grep/find/ls/jq/git -> grep{...}, query{from=\"refs\"|\"files\"|\"json\"|" ++
    "\"commits\"|\"diff\"|\"blame\",...}, git{}; stat/df -> stat{path=\"src/a.c\"} " ++
    "({exists,kind,size,is_dir,is_file}), disk{dir?, floor?} (raises below floor), " ++
    "disk_free{path?}; " ++
    "sqlite3 -> query{db=\"session\"|\"project\"|\"ymir\"|\"F\"," ++
    "schema=true|sql=...|from=\"...\"}; " ++
    "transcript{id=\"ID\", last?, grep?, role?, tool?}.\n" ++
    "  Logs/procs: read{path=\"run.log\",tail=30,match=\"ERROR\"}; " ++
    "wait_for{path=\"run.log\",match=\"EXIT\",seconds=120}; procs{match=\"X\",regex?}.\n" ++
    "  Bg: local j=run({cmd=\"sleep 9; make\",background=true}," ++
    "{structured=true}).job; ...; local r=run({job=j,wait=120}," ++
    "{structured=true}). Foreground run: 120s (timeout=N).\n" ++
    "  Checks/tests: steps{filters={\"name\"}, base?=\"main\"} (or steps{{name,command}}); " ++
    "tests{packages={\"pkg\"}}.\n";
const BULK_LINE =
    "  Bulk: preview paths/counts; use expect=N justified by scope, not copied from total, " ++
    "instead of dry=true.\n";
const LUA_BLOCK =
    "\nLua:\n" ++
    "  Output: text(a, b, ...) and print(a, b, ...) take any types, joined by a space; a " ++
    "list of like tables prints as a TOON table. .. and table.concat join numbers, booleans, " ++
    "and printable results directly: write \"ok=\" .. ok or text(r), never tostring(x). " ++
    "Result fields are non-nil (string text/tail/stdout/stderr, table rows/paths/lines/items; " ++
    "run{}.tail falls back to text/\"\"): never write (r.tail or r.text or \"\") " ++
    "or (r.rows or {}). " ++
    "Outside pcall a nil in .. gives [err#N] and a note.\n" ++
    "  Strings: raw [=[a\\.b]=] or tagged [=tag[...]=tag] (pick a distinct tag like [=edit[ " ++
    "to nest); fmt(\"%s %d %v\", ...); " ++
    "s:trim(); string.replace(s, old, new) -> text, count; re.* takes regex (RE2-like, " ++
    "no lookaround/backrefs); string.* takes Lua patterns; text_result works with ..\n" ++
    "  Lines: lines(path) iterates a file: for l, n in lines(\"run.log\") do; s:lines() or " ++
    "string.lines(s) iterates a string, 1 value per line.\n" ++
    "  Data: json.encode/decode, pick(r, fields, max?), store(key, v)/load(key) keep " ++
    "values across scripts, outcome() describes the last finished call.\n" ++
    "  Syntax: ipairs/pairs, #t, local a,b=f(); field inside call: text(f(x).text). io, os " ++
    "and setmetatable work; no require; never shell out with os.execute/io.popen (use the " ++
    "built-ins).\n";
const HELPERS_RW =
    "Helpers (\"-> a, b\": multi-return): query, grep, read, edit, write, run, git, " ++
    "http, help, continue, resume, pick, lines(path), stat, disk, " ++
    "disk_free, remove{caches?={\".zig-cache\",\"zig-out\"}, dir?} " ++
    "(build cache folders only, never other files), " ++
    "check, claim (parallel lanes only), search, stacks, wait_for, procs, changes, " ++
    "me(), parent(), siblings(), transcript{id, last?, grep?}.";
pub const HEAD_SEARCH =
    SEARCH_PRE ++ "read/edit" ++ SEARCH_POST ++ COMBOS_WRITE_1 ++ COMBOS_MID ++
    COMBOS_WRITE_2 ++ SHELL_AND_LUA_PRE ++ BULK_LINE ++ LUA_BLOCK ++ HELPERS_RW;
/// The older full head: models no longer read it; the golden tests run its published examples.
pub const DESC_HEAD =
    HEAD_CALLS ++ ORDER_FROM ++ HEAD_FAILURES ++ SCOUT_CLONE_HANDOFF ++ ".\n" ++
    TS_LINE ++ HEAD_SEARCH;

/// The head of the project's own lines (`.ymir/notes.json`, key `codemode`).
pub const PROJECT_HEAD = "\nShell to codemode in this project:";

pub const DATA_POINTER = "\nAs data (fields, required ones, return modes): contract(\"{s}\").";

/// The names of the native workflows, comma-separated, in the order of `NativeWorkflow`.
pub const NATIVE_WORKFLOW_NAMES = names: {
    var text: []const u8 = "";
    for (std.meta.fieldNames(NativeWorkflow), 0..) |name, index| {
        text = text ++ (if (index > 0) ", " else "") ++ name;
    }
    break :names text;
};

/// The `args` keys that every native workflow reads.
pub const NATIVE_ARGS_COMMON =
    "task:string, kind?:string (a subagent verb; default \"code\"), name?:string, " ++
    "model?:string, effort?:string, worktree?:boolean, group?:string";

/// What one native workflow runs, then the `args` keys it reads after `NATIVE_ARGS_COMMON`.
/// The switch has no `else`: a new `NativeWorkflow` tag does not compile without its line.
pub fn native_workflow_args(workflow: NativeWorkflow) []const u8 {
    return switch (workflow) {
        .plain => "1 work subagent; no host check, no review. No more keys.",
        .solo => "1 work subagent, then the host check; no review. No more keys.",
        .lane => "work subagent, host check, independent reviewer, rework on issues. " ++
            "rework_max?:integer (1), turn_budget?:integer (25).",
        .lane_merge => "lane, then the merge of the lane tip. rework_max?:integer (1), " ++
            "turn_budget?:integer (25), publish_delegated?:boolean (false: stops at ready, " ++
            "main is not updated).",
        .review => "1 read-only reviewer. review_tip?:string (the commit to review).",
        .review_panel => "up to 3 read-only reviewers at 1 tip. review_tip?:string, " ++
            "review_scopes?:(\"policy\"|\"tests\"|\"behavior\")[] (all 3).",
        .finding => "1 read-only investigation. verifier_command?:string (its exit code " ++
            "and tail attach to the finding).",
        .finding_fan => "1 to 4 read-only sub-question subagents, then 1 synthesis. " ++
            "sub_questions:string[] (required, 1 to 4 items).",
        .design => "lane rules for a design: no red/green, always 1 review. " ++
            "rework_max?:integer (1), turn_budget?:integer (25), open_decisions?:string[].",
        .docs => "lane rules for docs: no red/green, review only for a risky diff. " ++
            "rework_max?:integer (1), turn_budget?:integer (25).",
        .integrate => "merges frozen tips. merge_tips:(string|{head:string, " ++
            "branch?:string})[] (required), publish_delegated?:boolean (false: stops at " ++
            "ready, main is not updated).",
    };
}

/// One line for each native workflow, in the order of `NativeWorkflow`: "\n  NAME: text".
pub const NATIVE_WORKFLOW_ARGS = lines: {
    var text: []const u8 = "";
    for (std.enums.values(NativeWorkflow)) |workflow| {
        text = text ++ "\n  " ++ @tagName(workflow) ++ ": " ++ native_workflow_args(workflow);
    }
    break :lines text;
};

/// The multi-agent hierarchy, for the workflow and subagent help topics.
pub const HIERARCHY =
    "Hierarchy (orchestrator > workflow > subagents):\n" ++
    "  - orchestrator (subagent.orchestrator{}): owns a goal with many steps or lanes; it " ++
    "starts workflows and integrates their results.\n" ++
    "  - workflow (workflow.start{} from main, workflow.run{} from an orchestrator): durable " ++
    "steps from a journal; it starts the subagents, the host checks and the independent " ++
    "reviews.\n" ++
    "  - subagents (subagent.<verb>{}): 1 slice each; a workflow starts them, or main starts " ++
    "1 for a single slice.\n";

/// The form of one `steps` item of plan{}. The plan refusal gives the same text
/// (`STEP_FORM` in runner/coordination.zig): keep the 2 texts equal.
pub const PLAN_STEP_FORM = "A step is a string or {title=\"...\" (required), " ++
    "summary?=\"...\", accept?={\"criterion\", ...} (a list), needs?={1}, uses?={1}, " ++
    "who?=\"...\"}.";
/// A copy-paste call of the tools models call most, by bare name. In a run of an agent
/// session signature(NAME) shows it on its `Example:` line, contract(NAME) as its `example`
/// field and line; a run without a session keeps the recorded texts.
pub const EXAMPLES = std.StaticStringMap([]const u8).initComptime(.{
    .{
        "query",
        "local s = query{from=\"symbols\", path=\"src\", where={name=\"send\"}}; " ++
            "text(query{from=s.qid, to=\"callers\", callee=\"send\"})",
    },
    .{ "read", "text(read{path=\"src/main.zig\", lines={1,80}})" },
    .{
        "grep",
        "local r = grep{pattern=\"fn main\", path=\"src\"}; text(r.text)",
    },
    .{ "edit", "edit{path=\"src/main.zig\", lines={10, 12}, replace=\"new line\"}" },
    .{ "write", "write{path=\"notes.txt\", content=\"text\"}" },
    .{
        "run",
        "local r = run({cmd=\"zig build check\"}, {structured=true}); print(r.exit, r.tail)",
    },
    .{ "stat", "local s = stat{path=\"src/main.zig\"}; text(s.text)" },
    .{ "disk_free", "local d = disk_free{}; text(d.text)" },
    .{ "git", "text(git{paths={\"src/main.zig\"}, hunks=true})" },
    .{ "check", "local r = check{paths={\"src/main.zig\"}}; text(r)" },
    .{ "tests", "local r = tests{names={\"my_test\"}}; text(r.text)" },
    .{ "steps", "text(steps{{name=\"check\", command=\"zig build check\"}})" },
    .{ "http", "local r = http{url=\"https://api.example.com/status\"}; text(r.text)" },
    .{ "help", "text(help(\"git\"))" },
    .{ "continue", "continue{run=\"r1\"}" },
    .{ "resume", "resume{run=\"r1\", edit=1, lines={10, 12}, replace=\"new line\"}" },
    .{ "pick", "text(pick(r, {\"path\", \"line\"}))" },
    .{ "wait_for", "text(wait_for{path=\"run.log\", match=\"EXIT\", seconds=120})" },
    .{ "procs", "text(procs{match=\"zig\"})" },
    .{
        "lines",
        "for l, n in lines(\"run.log\") do if l:find(\"ERR\", 1, true) then print(n, l) end end",
    },
    .{ "re", "local m = re.find(line, [=[fn (\\w+)]=]); if m then print(m) end" },
    .{
        "query",
        "text(query{db=\"app.db\", sql=\"SELECT * FROM items LIMIT 10\"})",
    },
    .{
        "done",
        "done{status=\"pass\", summary=\"verified\", checks={{cmd=\"zig build check\", exit=0}}}",
    },
    .{ "msg", "msg{text=\"ready for review\"}" },
    .{ "skill", "skill{load=\"zig-lang\"}" },
    .{
        "subagent",
        "local s = subagent.orchestrator{task=\"fix foo, then review the diff\", " ++
            "accept={\"zig build check\"}, query_skip=\"scoped\"}; text(s.text)",
    },
    .{
        "workflow",
        "local w = workflow.start{name=\"lane\", args={task=\"fix src/foo.zig\"}}; " ++
            "text(w.text)",
    },
});
pub const PLAN_ACTIONS =
    "\nActions: create{title,steps,summary?}; step " ++
    "append{plan?,title,summary?,needs?,uses?,accept?,skills?}, " ++
    "update{plan?,step,state?,brief?,who?,needs?,uses?,accept?,skills?,notes?,checks?={{n=1 " ++
    "(criterion number),pass=true,note?}}} (no title); entry{plan?,step,kind,text,verdict?} " ++
    "(no state; review verdict=approve|changes); show{plan?,step?,all?,after?}; list{}; " ++
    "continuation{text}; decide{plan?,step?,what?,why?,evidence?,result?,decision?}. A " ++
    "create step is {title (required), summary?, accept?={...} (a list)}, not " ++
    "description/acceptance/check/verify; updates use brief, not summary. No owner field: " ++
    "use who where supported. The host closes a step from the child's typed done{} " ++
    "result. Skills metadata does not " ++
    "authorize skill selection.";

pub const WORKFLOW_GUIDE =
    "\n\nBindings: args, subagent.<verb>{task, name?, model?, worktree?, group?, of?, " ++
    "query?, query_skip?} (verbs: code, fix, investigate, design, docs, review, eval, " ++
    "summarize; subagent.start{..., kind?} also supported), wait{runs?}, " ++
    "sleep{ms}, decide{question, options?}, state.mail{}." ++
    "\nNamed lookup (name= without code/path): 1. <project>/.ymir/workflows/<name>.lua, " ++
    "2. ~/.ymir/workflows/<name>.lua, 3. built-in native workflows." ++
    "\nReplay rule: a program must call the same steps in the same order; " ++
    "reads of state are not steps." ++
    "\nTips: pass long briefs in args={...} (avoid nested brackets in code); set " ++
    "worktree=false to edit the current checkout; name the source files in the task when " ++
    "it works on checkout source (caller qids do not cross into a workflow; " ++
    "query_skip is refused for source tasks); an orchestrator starts and waits in one " ++
    "script with local w = workflow.run{...}; text(subagent.wait{ids={w.run}}); main uses " ++
    "workflow.start{...}, and its end comes as mail." ++
    "\nExamples (also under examples/workflows/):" ++
    "\n-- simple (examples/workflows/simple.lua):\n" ++
    \\local c = subagent.start{
    \\  task = args.task or "implement change", kind = "code", query_skip = "example",
    \\}
    \\local w = wait{runs = {c.run}}
    \\return w.runs[1].result
    ++ "\n-- intermediate (examples/workflows/review_loop.lua):\n" ++
    \\local c = subagent.start{
    \\  task = args.task or "implement", kind = "code", query_skip = "example",
    \\}
    \\local w = wait{runs = {c.run}}
    \\local r = subagent.start{
    \\  task = "review " .. c.run, kind = "review", of = c.run, query_skip = "example",
    \\}
    \\local rw = wait{runs = {r.run}}
    \\if rw.runs[1].result:find("changes", 1, true) then
    \\  local f = subagent.start{task = "rework", kind = "fix", query_skip = "example"}
    \\  return wait{runs = {f.run}}.runs[1].result
    \\end
    \\return w.runs[1].result
    ++ "\n-- advanced (examples/workflows/parallel_lanes.lua):\n" ++
    \\local a = subagent.start{
    \\  task = args.a or "lane A", kind = "code", query_skip = "example",
    \\}
    \\local b = subagent.start{
    \\  task = args.b or "lane B", kind = "code", query_skip = "example",
    \\}
    \\local w = wait{runs = {a.run, b.run}}
    \\return w.runs[1].result .. "; " .. w.runs[2].result
    ;

/// The read{} line of both cores: the call form, then 1 line per mode with exact result fields.
const READ_SHAPES =
    "- read{path|paths|qid,lines?={a,b},tail?,json?|jsonl?,symbol?|symbols?,outline?}:\n" ++
    "  path->{path,content,text,lines,total,first,last}: raw content/lines, N#tag text; <=800L " ++
    "(huge cut w/ notice), else lines={a,b}(1-based incl)|tail=N(<=2000).\n" ++
    "  paths={\"a\",\"b\"}|qid=g.qid->{items={{path,content,text,total,first,last}},paths,text} " ++
    "(<=400L/file).\n" ++
    "  json=true->{data,json,text}; jsonl=true->{rows,items,text} (1 obj/non-blank line; no " ++
    "r.jsonl).\n" ++
    "  outline=true|symbol=\"name\"|symbols={\"a\",\"b\"}->{path,items={{name,first,last}}," ++
    "total,text}: symbol(s) need exact def names in file (outline=true/grep{} first); " ++
    "text=whole defs.\n";
/// The grep{} line of both cores.
const GREP_LINE =
    "- grep{pattern|patterns,path?,glob?,regex?=true,context?,body?}->{rows,paths,qid,total," ++
    "text} (rows:{path,line,col?,text}; regex=false literal, no |): path=dir|file; context=N; " ++
    "body=true def; no hit: rows={},total=0; qid=hit files.\n";
/// The check{} and tests{} lines of both cores. check{} runs the project's configured checks.
const CHECK_LINES =
    "- check{paths?={...},expect?}->{ok,report,items,text}: project's configured checks (no " ++
    "paths: whole project); items={{path,line,col?,severity,message}}; no .exit field " ++
    "(read r.ok).\n" ++
    "- tests{packages?,names?,seconds?,expect?}->{ok,passed,failed,exit,text} (+skipped," ++
    "timed_out,failures={{name,path?,line?,message}}): sync (seconds? timeout, no job); " ++
    "names={\"...\"} runner-defined filters; packages={\"...\"}; return to emit .text, not " ++
    "only .ok/counts.\n";
/// The run{} line of both cores. Kept as 1 line so SHELL_CUTS drops it whole.
const RUN_LINE =
    "- run{cmd=\"str\"|{...},timeout?,background?,expect?=\"ok\"|\"any\"|\"fail\"}->{ok,exit," ++
    "state,text,tail,ms,job?} (tail=last 30L) (ONLY builds, tests, project scripts; MUST NOT " ++
    "shell out: no sh -c/curl/git/cat/sed/rg/find/ls/ps/df/jq/sqlite3/sleep or py/node/rb/pl; " ++
    "use tools above, http{}, and Lua). Ended: state=\"exited\", ok=(exit==0), no throw. No " ++
    "timeout >45s->bg job: ok=true, exit=-1, state=\"running\", job=J (not pass). Pass: " ++
    "r.exit==0, never r.ok alone (r.ok verdict only if r.state~=\"running\"), or timeout=N " ++
    "(<=3600s, no job; timeout->state=\"timed_out\", ok=false, timed_out=true, non-zero " ++
    "exit). run{job=J,wait?=seconds|true,kill?}->{state,exit?,tail,text}; bg/log: " ++
    "help{load=\"waits\"}.\n";
/// The Lua and regex notes of both cores.
const LUA_LINE =
    "Lua: ?/absent row fields (dir lacks lines) may be nil: (r.exit or \"-\"). Result " ++
    "text/list never nil (no `or \"\"`/`or {}`). 2 return values (not table): local m, why = " ++
    "wait{mail=true,seconds?=30} (mail|nil,why; <=120s). skill{load=\"name\"}->string. " ++
    "Also: s:trim(), s:replace(old,new)(literal), json.encode/decode, json.array{}, " ++
    "io/os/setmetatable.\n" ++
    "Regex vs Lua patterns: grep{}, filter({match=...}), re.* take linear-time RE2-like regex " ++
    "in [=[...]=]: \\d \\w \\s \\b (?:...) *? +? {n,m}; # literal (re.*: comment only in x); " ++
    "combined inline flags (?i)(?m)(?x)(?im) or flags=\"im\" (b=bytes). Unsupported (throws): " ++
    "(?s) dotall (use [\\s\\S]), lookaround, backrefs (\\1), \\x; max 9 groups. " ++
    "re.find(s,pat,init?,flags?)->start,end,caps...|nil (1-based incl); " ++
    "re.match(s,pat,init?,flags?)->match|caps|nil; re.find_all(s,pat,flags?)->list " ++
    "(0: match, 1: group 1, >=2: table); re.gsub(s,pat,repl,n?,flags?)->str,n " ++
    "(repl:%0-%9 str/table/fn); " ++
    "re.gmatch(s,pat,flags?)->iter. string.find/match/gmatch/gsub & count(str,pat) take Lua " ++
    "% patterns; literal: s:find(\"x\",1,true), count(s,\"\\n\",true).";
const CORE_QUERY =
    "- query: 2 modes (never mix). rows keyed by col (r.rows[1].path; guard empty results with " ++
    "if r.rows[1] then ... or r:first() before indexing); count=page rows (not total); " ++
    "more=rows remain.\n" ++
    "  Mode 1, entities (plural, no db=): " ++
    "query{from=\"files\"|\"symbols\"|\"refs\"|\"callers\"|\"commits\"|\"requests\"|\"reports" ++
    "\"|\"sessions\"|\"handoffs\"|\"backlog\"|\"lessons\"|\"runs\"|\"plans\"|\"steps\",schema?," ++
    "path?,glob?,where?,select?,order?,limit?,depth?,full?,of?}->{rows,count,more,qid,text} " ++
    "(no unlisted flags e.g. all=true; bad from= lists valid; rare: help{load=\"db\"}). " ++
    "continue=r.qid, from=r.qid+where, read{qid=r.qid}.\n" ++
    "    from= required; schema=true before unknown col. where:{col=v}|{col={op=v}} " ++
    "(ne|gt|lt|ge|le|like|contains|icontains|prefix|suffix|not_in|null|between,[\"in\"]={...}), " ++
    "ANDed (match col type: int/bool, not str; sessions uses updated, not created). " ++
    "select={\"col\",...} REPLACES defaults (bare names, never \"runs.model\"). " ++
    "order=\"col\"|\"-col\"|\"col desc\"; limit=N.\n" ++
    "    path=\"dir\" scopes files/symbols/refs (default \".\"). files: recursive (files " ++
    "only); depth=1 lists dir children (files+dirs); rows:{path,mtime,kind?,depth?,lang?," ++
    "lines?,bytes?,ext?} (kind/depth only w/ depth=; dir lacks lines/bytes). refs: " ++
    "where={name=\"...\"}. handoffs: where={run=\"<id>\"} (single exact run ID), full=true " ++
    "keeps long cells.\n" ++
    "  Mode 2, SQLite (singular tables, db= required): " ++
    "query{db=\"project\"|\"planner\"|\"ymir\"|\"session\"|\"<session_or_run_id>\",of?," ++
    "schema=true|sql=...|from=\"<table>\"}->{columns,rows,count,more,text} (never " ++
    "query{sql=...} w/o db=). ALWAYS schema=true before sql=; no tables " ++
    "planner/backlog/requests/transcript/messages (Mode 1); 4000B cell cap (use " ++
    "json_extract(c,'$.k')/substr/octet_length). Tables/limits/cap: help{load=\"db\"}.\n" ++
    "  Scope (BOTH Mode 1 & Mode 2): Ymir run/plan/session data is scoped to YOUR OWN session " ++
    "tree by default (0 rows in a fresh session with no child runs) -- this applies to Mode 1 " ++
    "runs/reports/handoffs/plans/steps/requests/events/mail/decisions/messages AND to Mode 2 " ++
    "db=\"project\" (run/event/mail/run_*), db=\"planner\", and db=\"ymir\" " ++
    "(queue/ask_log/usage_ledger). Unscoped without of=: sessions (machine-wide), lessons, " ++
    "backlog, and db=\"project\" lesson/setting. To read another session's runs or tables, " ++
    "list IDs with query{from=\"sessions\"} then pass of=\"<session_or_run_id>\" on Mode 1 or " ++
    "Mode 2 (e.g. query{from=\"runs\",of=sid} or query{db=\"project\",of=sid,sql=...}), or " ++
    "db=\"<session_or_run_id>\" for its session.db.\n" ++
    "- transcript{id?=\"session\",last?,limit?=50,grep?,role?=\"user\"|\"assistant\"|" ++
    "\"toolResult\",tool?}->{items={{n,at,role,tool?,is_error,text}},more,text}: fn (not " ++
    "table); filters first, last=N newest.\n";
/// The 3 waits and run management calls for roles that delegate. `starter` is the workflow call
/// whose `.run` ID `subagent.wait` accepts (`subagent_text` in runner/coordination.zig).
fn wait_forms(comptime starter: []const u8) []const u8 {
    return "Waits (strict; help{load=\"waits\"}): mail: wait{mail=true,seconds?=30} (2 vals, " ++
        "see Lua; child end=mail). children: subagent.wait{ids={...},mail?,seconds?=30} " ++
        "(subagent/" ++
        starter ++
        " .run IDs)->{[id]={id,state,phase?,reason?,report?,verdict?,text},notice?,woke_by?," ++
        "mail?}: wakes on ANY end/timeout (<=120s); w[id].state: \"ended\" or live " ++
        "\"running\"|\"waiting\"|\"timeout\" (wait again); mail=true wakes on mail too " ++
        "(woke_by=\"mail\"|\"run\"|\"timeout\"; wait{runs=...} workflow-only). job/log: " ++
        "wait_for{job=J,seconds?=120}|wait_for{path,match,seconds?}->{found,reason,seconds," ++
        "line?,tail,text,exit?}. Never poll children (end=mail; no wait/status loop; wait only " ++
        "when idle).\n" ++
        "Manage: subagent.status{id?}->{...,text}|subagent.cancel{id,force?,reason?}->{text}. " ++
        "workflow.patch/code: help{load=\"workflow\"}.";
}

/// Two crisp mental-model blocks at the top: Engine & VM, then Output, Errors & Rules.
pub const DIRECT_INTRO =
    "Engine & VM: custom Zig Lua 5.4, bare Ymir globals (no require/os.execute/io.popen). VM " ++
    "extensions: (a) `:` calls data helpers on any plain list var, string, or tool result " ++
    "(d.map=nil; callable fields win, non-callable fields like q.count or r.first fall back to " ++
    "helper: q:count() & q:count(pred) work); table literals need parens: ({\"a\",\"b\"}):map(f), " ++
    "never {\"a\",\"b\"}:map(f) (syntax err). (b) try(expr). (c) .. joins str/num/bool " ++
    "(\"ok=\"..r.ok; never ++/+, never tostring(); nil fails). (d) raw strings [=[...]=] & " ++
    "[=tag[...]=tag] (open [=tag[, close ]=tag] with BOTH ] brackets -- in tables: " ++
    "{replace=[=e[...]=e]}, never {replace=[=e[...]=e}; no \\ escapes, 1st \\n dropped; closing " ++
    "tag not in text; never [[...]] around ]]). Parallel: consecutive read/grep run in parallel " ++
    "(in return{...}/try(...)); query{}, effects, map/flat_map callbacks end batch (do NOT " ++
    "parallelize across calls)--reads first; effects in order. Minimize turns: 1 " ++
    "call per known edit, <=2 for multi-file.\n" ++
    "Output, Errors & Rules: `return {k=v,...}` prints sorted === k === blocks (tool->.text, " ++
    "table/list->TOON, nil omitted). text()/print() emit side-channel & return nil (join .. " ++
    "r.text, never .. text(r)). Throws stop at once (writes stay, no rollback; " ++
    "resume{run=\"rN\",...}). Errors: try(expr) wraps ANY throwing call " ++
    "(read/grep/query/edit/write/plan/starts/helpers; 1 expr, never try(f,x)): ok->val (adds " ++
    "ok=true if absent); err->{ok=false,text,error,rows={},items={},lines={}} (text has " ++
    "hints). Test r.ok==false, never not r.ok (only plain list has ok==nil; .ok on str/num " ++
    "throws). Uncaught: engine limit/host stop; last-stmt try(...) prints nothing (return " ++
    "it). Stop rule: run/check/tests default expect=\"ok\" (ok=false returns, stops before " ++
    "next effect unless script read r.ok/r.exit/r.tail). expect=\"any\" on " ++
    "run/git/check/tests keeps fields (run:exit,tail,ms; git:exit,text; check/tests:ok,text); " ++
    "never try() those 4 (run loses exit,tail,ms; check/tests don't throw). expect=\"fail\": " ++
    "success errors (help{load=\"expect\"}). pcall(f,x)->ok,val catches refusals. Closed " ++
    "world (discover, never guess): only listed args, finite a|b|c enums, " ++
    "dbs/tables/cols/fields exist (else throws); check schema=true/Discovery/grep{}/files. " ++
    "Sig: a? opt, a?=v def, a|b pick 1, {{...}} list, ->{a,b?} fields.";

/// Data helper contracts and pipeline example.
const DIRECT_SHAPE =
    "- Data helpers (REQUIRED: NEVER write for/ipairs/pairs/gmatch loops or out[#out+1]=...; " ++
    "help{load=\"data\"}). Unwrap xs: read{path}->.lines(raw), " ++
    "read{paths|qid|outline|symbol|symbols}->.items, grep/query/read{jsonl}->.rows, " ++
    "str->lines(filter/take), try-fail->{}. key_or_fn: field|\"a.b\"|fn(x,i).\n" ++
    "  filter(xs,pred): {k=v}|{k={op=v}} (contains|prefix|suffix|match|ne|lt|le|gt|ge; " ++
    "match=regex)|{k={[\"in\"]={\"a\",\"b\"}}} (never one_of: matches nothing)|bare {op=v} on " ++
    "str ({match=\"fail|warn\"})|fn(x,i). first(xs,pred?)->item|nil. map(xs,key_or_fn) (drops " ++
    "nil). flat_map(xs,key_or_fn?) splices unwrapped (skips nil/{}/fail).\n" ++
    "  pick(xs,{\"name\",\"line\"})->{items,total,text}: receipt (p.items[1].name, " ++
    "p[1]==nil); keeps named+path&line if present; strict (absent from all rows throws: " ++
    "keys(xs[1])/map); empty->{items={},total=0} (never throws); unwrapped by helpers -> " ++
    ":pick last.\n" ++
    "  sort_by(xs,key_or_fn?,\"asc\"|\"desc\"?) (nil last in asc&desc, stable). " ++
    "take(xs,n|-n) first|last n; take(xs,n,offset) (1-based). count(xs,pred?) " ++
    "list/table/unwrapped; count(str,pat) Lua % pat (pat required on str); count(str,s,true) " ++
    "literal. count_by(xs,key_or_fn?,top?)->{key,count} desc. uniq(xs,key_or_fn?), " ++
    "sum(xs,key_or_fn?), keys(tbl)(sorted), values(tbl), split(s,sep?=\"\\n\"), " ++
    "join(xs,sep?=\"\\n\"). Keyed (end chain): group_by(xs,key_or_fn?)->{[key]=list}, " ++
    "index_by(xs,key_or_fn)->{[key]=item}(last wins), " ++
    "stats(xs,key_or_fn?)->{count,sum,min?,max?,avg?}.\n" ++
    "  Strings: :filter,:take,:count,:split,:trim,:replace. Pipeline: return " ++
    "grep{pattern=\"DIRECT_\",path=\"src\"}:filter({path={contains=\"codemode\"}}):" ++
    "sort_by(\"line\",\"desc\"):take(10):pick({\"path\",\"line\",\"text\"})\n";
const RECIPE_READS =
    "- Batch reads: return {a=read{path=\"a\"},rest=read{paths={\"b\",\"c\"}}," ++
    "hits=grep{pattern=\"sym\",path=\"src\",body=true}} -- never split <=800L.\n";
/// The batch-run recipe of both recipe lists. Prefix `\n- Batch runs (` matches SHELL_CUTS.
const RECIPE_RUNS =
    "- Batch runs (expect=\"any\",timeout=N: no job): return names:map(function(n) local " ++
    "r=run{cmd={\"zig\",\"build\",\"test\",\"-Dfilter=\"..n},timeout=300,expect=\"any\"}; " ++
    "return {f=n,ok=(r.exit==0),log=r.text:filter({match=\"passed|failed\"}):take(-3):" ++
    "join(\"/\")} end)\n";
/// The try(expr) recipes of both recipe lists.
const RECIPE_TRY =
    "- Independent sections (try(expr)): return {a=try(read{path=\"src/a.zig\"})," ++
    "b=try(read{path=\"src/b.zig\"})}\n" ++
    "- Fan-out/collect (skip fail): return paths:flat_map(function(p) return " ++
    "try(grep{pattern=\"TODO\",path=p}) end):count_by(\"path\",15) -- keep fail: " ++
    "x.res.ok==false\n";

/// The recipes of a role that edits.
pub const DIRECT_PATTERNS_EDIT =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    "- Edit+Verify: edit{path=p,edits={{lines={a,b},replace=[=edit[...]=edit]}}}; return " ++
    "{check=check{paths={p}}} -- insert: line=N,before|after=[=edit[...]=edit] (not replace); " ++
    "fresh read{}/grep{} lines/\"N#tag\", never memory; no check on docs.\n" ++
    "- Hits->files: local g=grep{pattern=\"sym\",path=\"src\"}; return {hits=g," ++
    "files=read{qid=g.qid}}; bulk: edit{qid=g.qid,steps={{find=\"old\"," ++
    "with=\"new\"}},expect=N} (or glob=\"src/**/*.zig\").\n" ++
    RECIPE_RUNS ++
    "- Independent checks (expect=\"any\",gate a.exit==0): local a=run{cmd={\"zig\",\"fmt\"," ++
    "\"--check\",\"src/main.zig\"},expect=\"any\"}; local b=check{paths={\"src/main.zig\"}," ++
    "expect=\"any\"}; if a.exit == 0 and b.ok then git{\"add\", \"-A\"}; git{\"commit\", " ++
    "\"-m\", \"Fix formatting\"} end; return {fmt=a,check=b}\n" ++
    RECIPE_TRY ++
    DIRECT_SHAPE;

/// The recipes of a read-only role.
pub const DIRECT_PATTERNS_RO =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    "- Hits->files: local g=grep{pattern=\"sym\",path=\"src\"}; return {hits=g," ++
    "files=read{qid=g.qid}}.\n" ++
    RECIPE_RUNS ++
    "- Independent checks (expect=\"any\",gate a.exit==0): local a=run{cmd={\"zig\",\"fmt\"," ++
    "\"--check\",\"src/main.zig\"},expect=\"any\"}; local b=check{paths={\"src/main.zig\"}," ++
    "expect=\"any\"}; return {fmt=a,check=b}\n" ++
    RECIPE_TRY ++
    DIRECT_SHAPE;
pub const DIRECT_CORE_EDIT =
    "\n" ++
    "Core tools (->table w/ .text unless string):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- edit: 2 forms (never mix)->{ok,text,files_changed,edits_applied,changed_paths} " ++
    "(text=receipt w/ new N#tag); refusal throws, writes nothing.\n" ++
    "  positional (session-read): edit{path,lines={a,b}|{\"a#tag\",\"b#tag\"}|" ++
    "line=N|\"N#tag\",replace|before|after,edits?,seen?,force?,dry?}: lines+replace swaps " ++
    "incl range; line+before|after inserts; line+replace swaps 1L; whole lines (trailing " ++
    "\\n opt), no old text; replace=\"\" deletes; replace=\"\\n\" leaves 1 empty line; #tag " ++
    "verifies; edits={{line|lines,replace|before|after},...} pre-call disjoint; later lines " ++
    "renumber (receipt/fresh read{}); seen=true skips read check (check{}/compiler/diff " ++
    "only).\n" ++
    "  bulk find/replace: edit{path|glob|qid,steps={{find,with,regex?=false}},expect=N,dry?}: " ++
    "all matches; top-level expect=N = total across steps & files (mismatch throws, no " ++
    "write).\n" ++
    "- write{path,content}->string (create/replace); write{path,append=\"text\"}.\n" ++
    "- git{\"status\",\"-s\"}|git{args={...},dir?}->{ok,exit,text,stdout,stderr}: argv, no " ++
    "shell (git{\"add\",\"-A\"}; git{\"commit\",\"-m\",MSG}; git{\"mv\",a,b}; " ++
    "git{\"rm\",p}; git{\"push\"}); opts after list (dir,expect=\"any\"); fail stops unless " ++
    "expect=\"any\"; pcall(git,{...}) catches refusal. Report (named keys): git{}|" ++
    "git{staged?,hunks?,base?,range?,paths?,log?}->string (no .stdout; help{load=\"git\"}).\n" ++
    CHECK_LINES ++
    RUN_LINE ++
    LUA_LINE;
pub const DIRECT_CORE_RO =
    "\n" ++
    "Core read tools (->table w/ .text unless string):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- git{\"status\",\"-s\"}|git{args={...},dir?}->{ok,exit,text,stdout,stderr}: argv, no " ++
    "shell (git{\"log\",\"--oneline\",\"-n\",\"5\"}; git{\"diff\",\"A..B\",\"--stat\"}; " ++
    "git{\"show\",\"REV:PATH\"}); opts after list (dir,expect=\"any\"); fail stops unless " ++
    "expect=\"any\". Report (named keys): git{}|git{staged?,hunks?,base?,range?,paths?," ++
    "log?}->string (no .stdout; help{load=\"git\"}).\n" ++
    CHECK_LINES ++
    RUN_LINE ++
    LUA_LINE ++
    "\n" ++
    "Read-only role: edits, writes and git writes are refused (incl shell/io/os); report " ++
    "needed change.";
pub const DIRECT_JIT =
    "\n" ++
    "More: stat{path}->{path,exists,kind?,size?,is_file,is_dir,mtime_ns?,text} " ++
    "(missing:exists=false), procs{match?, regex?} -> " ++
    "{items={{pid,ppid,etime,rss_kb,job?,command}},text}, " ++
    "disk_free{path?}->{path,free_bytes,total_bytes,text}.\n" ++
    "Discovery (load topics 1st): " ++
    "help{load=\"http\"}|help{topics=true}|help(\"topic\")|signature(\"name\")|" ++
    "contract(\"name\") (always on: db,expect,data,waits,lessons; help(\"topic\") searches; " ++
    "contract=signature as data).";
pub const DIRECT_DELEGATE_MAIN =
    "\n" ++
    "Delegation (orchestrator>workflow>subagents): starts return .run (str) at once; " ++
    "end=mail; task=full brief.\n" ++
    "Multi-step/lanes->subagent.orchestrator{task,accept={...},query|query_skip}|" ++
    "workflow.start{name|code,args?}->{run,text} (code=inline Lua; native names: " ++
    NATIVE_WORKFLOW_NAMES ++
    "; workflow.start{name=\"lane\",args={task=\"...\",kind?,name?,model?,effort?," ++
    "worktree?}}=code+independent review; native args lack accept/query--put checks/paths in " ++
    "task; help{load=\"workflow\"}).\n" ++
    "1 slice->subagent.code|fix|docs{task,accept={...},query|query_skip} (edits; " ++
    "accept=checks/criteria)|subagent.investigate|design{task,query|query_skip} (no accept)|" ++
    "subagent.review{of?=...,task}|eval{of=...} (of=finished run ID)->{run,role,text}; 2nd " ++
    "concurrent raw subagent.code from main refused: use workflow.start or " ++
    "subagent.orchestrator.\n" ++
    "Scout: query={{clone=r.qid}} (list of {clone=qid})|query_skip=\"why\". subagent.* opts: " ++
    "query|query_skip, accept (edit), name?, model?, " ++
    "effort?=\"low\"|\"medium\"|\"high\"|\"xhigh\".\n" ++
    "No duplicate child work; review delegated code diffs before merge " ++
    "(subagent.review{of=<run_id>}; lane self-reviews). subagent.handoff{id=\"<run>\"}->" ++
    "{text}.\n" ++
    "Plan (survives folds): " ++
    "plan{action?=\"create\"|\"step\"|\"entry\"|\"decide\"|\"show\"|\"list\"|\"drop\"|" ++
    "\"continuation\",...}->{plan?,id?,text}: 1 live/delivery (<=8 steps); no action: " ++
    "title/steps create, step updates; plan=N (=id=N) picks plan.\n" ++
    "  create: local pl=plan{title=\"...\",summary?=\"...\",steps={...}}->{plan,id,text}; " ++
    "step 1 active. " ++ PLAN_STEP_FORM ++
    " Never description/acceptance/check/verify.\n" ++
    "  update: plan{step=N,state?=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\"," ++
    "brief?=\"...\",accept?={...},notes?=\"...\",checks?={{n=1,pass=true,note?=\"...\"}}} " ++
    "(brief=step text, never summary/title).\n" ++
    "  add: plan{action=\"step\",title=\"...\",summary?=\"...\"} (no state/brief/notes/checks " ++
    "w/ title). read: plan{action=\"show\",step?}|plan{action=\"list\"}. end: " ++
    "plan{action=\"drop\",plan?}; continuation=user request only.\n" ++
    "  record: plan{action=\"entry\",step=N,kind=\"task\"|\"report\"|\"review\"|\"fix\"," ++
    "text=\"...\",verdict?=\"approve\"|\"changes\"} (review needs verdict)|" ++
    "plan{action=\"decide\",what=\"...\",why=\"...\",evidence=\"sha,file:line,URL\"," ++
    "result?=\"...\"}.\n" ++
    "Ask: ask_user{questions={{question=\"...\",options={\"A\",\"B\"}," ++
    "kind?=\"choice\"|\"confirm\"|\"number\"|\"rank\"|\"text\"}}}->string. " ++
    "Msg: msg{to,text}->{resumed?,text} (to=run ID; ended child resumes w/ text, " ++
    "resumed=id).\n" ++
    wait_forms("workflow.start");
pub const DIRECT_MAIN_RESTRICTED =
    "\n" ++
    "Coordination: ask_user{questions={{question=\"...\",options={\"A\",\"B\"}," ++
    "kind?=\"choice\"|\"confirm\"|\"number\"|\"rank\"|\"text\"}}}->string; local m, why = " ++
    "wait{mail=true,seconds?=30} (2 values, see Lua).";

pub const DIRECT_DELEGATE_ORCHESTRATOR =
    "\n" ++
    "Delegation: starts return .run (str) at once; end=mail; task=full brief. Run children " ++
    "via workflow.run{name|code,args?}->{run,text} (code=inline Lua; native args lack " ++
    "accept/query--put checks/paths in task) using " ++
    "subagent.code|fix|docs{task,accept={...},query|query_skip} (edits; accept=checks/" ++
    "criteria)|subagent.investigate|design{task,query|query_skip} (no accept)|" ++
    "subagent.review{of?=...,task} (of=finished run ID)->{run,role,text} (opts: " ++
    "query={{clone=r.qid}} list or {clone=r.qid}|query_skip=\"why\", accept, name?, model?, " ++
    "effort?).\n" ++
    "Msg: msg{to?=parent, text} -> {resumed?,text} (default parent, or run ID; ended child " ++
    "resumes w/ text, resumed=id).\n" ++
    wait_forms("workflow.run") ++
    "\n" ++
    done_guidance(.orchestrator);

pub const DIRECT_SUBAGENT =
    "\n" ++
    "Coordination: msg{to?=parent, text} -> {resumed?,text} (default parent, or " ++
    "to=\"<run id>\"). local m, why = wait{mail=true,seconds?=30} (2 values, see Lua).";

pub const DIRECT_SUBAGENT_REPORT = DIRECT_SUBAGENT ++ "\n" ++ done_guidance(.generic);
pub const DIRECT_ORACLE = DIRECT_SUBAGENT;
