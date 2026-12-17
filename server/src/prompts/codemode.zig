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
    "grep{}, files{}, symbols{}, db{}, git{}, run{}, http{}, help(), continue{}, " ++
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
    "  you know a name -> symbols{kind=\"defs\"|\"refs\"|\"callers\"} (AST rows, no noise)\n" ++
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
    "  Query: files{}, symbols{}, db{} share QueryOpts (where?, select?, order?, limit?, offset?, " ++
    "schema?, continue?, full?) -> {rows,count,more,qid,text}. Filter ops: where={col=val|{ne|" ++
    "contains|icontains|like|prefix|suffix|gt|gte|lt|lte|one_of|[\"in\"]|not_in|between|" ++
    "null|[\"not\"]=...}} (files: kind=\"dir\" lists folders; depth=1 lists direct entries; " ++
    "paths=d.qid lists their files). " ++
    "db{} entities: Files (json, jsonl, sections, zon, toml, csv, env), " ++
    "Git (commits, diff, hunks, blame, status, branches, git_coupled, git_churn, " ++
    "symbol_history), Obs (logs, procs, diagnostics), Ymir (runs, events, mail, messages, " ++
    "plans, steps, criteria, entries, lessons, settings, backlog, requests, reports, " ++
    "sessions), SQLite (target=). Pipe/page: " ++
    "continue=r.qid, from=r.qid, to=\"...\", paths=r.qid, recall=r.qid; contract(\"db\")";
pub const HEAD_FAILURES =
    HEAD_FAILURES_TOP ++ WHEN_RW ++ FILES_READ ++ FILES_WRITE ++ QUERY_LINE;
/// Appended to the Query line only when the agent can delegate (`subagent.code`).
pub const SCOUT_CLONE_HANDOFF =
    "; handoff: subagent.code{task=..., accept={\"<check>\"}, query={{clone=r.qid}}}";
/// Only when a tree-sitter grammar covers a project file type.
pub const TS_LINE =
    "  Structure: read{path=\"src/a.c\",outline=true|region={line=12}|symbols={\"A\",\"B\"}}; " ++
    "symbols{kind=\"refs\",path=\"src\",name=\"old_name\"}; " ++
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
    "Pipeline (symbols->callers->git_churn): local s=symbols{path=\"src\"," ++
    "name=\"send\"}; local c=symbols{kind=\"callers\",paths=s.qid,name=\"send\"}; " ++
    "text(db{from=c.qid,to=\"git_churn\",window=50})\n" ++
    "Grep->read: local g=grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
    "text(read{paths=g.qid})\n" ++
    "Dirs->files: local d=files{where={kind=\"dir\",path={prefix=\"src\"}}}; " ++
    "text(files{paths=d.qid})\n" ++
    "Structured files (json/zon/toml/sections): text(db{from=\"json\",path=\"config\"," ++
    "where={key=\"port\"}})\n";
const COMBOS_WRITE_1 =
    "Explore+edit+check: local q=symbols{path=\"src\",name=\"foo\"}; " ++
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
    "Small projection: local r=symbols{kind=\"refs\",path=\"src\",name=\"main\"}; " ++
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
    "  rg/grep/find/ls/jq/git -> grep{...}, files{...}, symbols{...}, db{from=\"json\"|" ++
    "\"commits\"|\"diff\"|\"blame\",...}, git{}; stat/df -> stat{path=\"src/a.c\"} " ++
    "({exists,kind,size,is_dir,is_file}), disk{dir?, floor?} (raises below floor), " ++
    "disk_free{path?}; " ++
    "sqlite3 -> db{target=\"session\"|\"project\"|\"ymir\"|\"F\"," ++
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
    .{ "files", "local f = files{path=\"src\", depth=1}; text(f.text)" },
    .{
        "symbols",
        "local s = symbols{path=\"src\", name=\"send\"}; local d = s.rows[1]; " ++
            "return {def=d, callers=symbols{kind=\"callers\", name=\"send\", path=\"src\"}}",
    },
    .{ "read", "text(read{path=\"src/main.zig\", lines={1,80}})" },
    .{
        "grep",
        "local r = grep{pattern=\"fn main\", path=\"src\"}; text(r.text)",
    },
    .{
        "edit",
        "edit{path=\"src/main.zig\", lines={10, 12}, replace=\"new line\"}; " ++
            "edit{path=\"src/a.zig\", find=\"old\", with=\"new\", kinds={\"code\"}}",
    },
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
        "db",
        "text(db{target=\"app.db\", sql=\"SELECT * FROM items LIMIT 10\"})",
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
    "\nNamed lookup (name= without code/path): 1. <project>/.ymir/workflows/<name>.{zon,lua}, " ++
    "2. ~/.ymir/workflows/<name>.{zon,lua}, 3. built-in native workflows." ++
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

/// The read{} line of both cores: 1 line per mode with exact result fields.
const READ_SHAPES =
    "- read{path|paths|qid, lines?={a,b}|{{a,b},{c,d}}, tail?, json?|jsonl?, symbol?|symbols?, " ++
    "outline?} -> table (each mode has .text):\n" ++
    "  path -> {path,content,text,lines,total,first,last}: content = raw file string; .lines = " ++
    "list of raw lines (lines={a,b} is 1-based inclusive; lines={{a,b},{c,d}} reads multiple " ++
    "ranges in 1 call); text = N#tag refs for edits. Whole file up to 800 lines (huge files cut " ++
    "with notice); for more use lines or tail=N (max 2000).\n" ++
    "  paths={\"a\",\"b\"} | qid=g.qid -> {items={{path,content,text,total,first,last}},paths," ++
    "text} (up to 400 lines each).\n" ++
    "  json=true -> {data,json,text} (r.data.key); jsonl=true -> {rows,items,text} (1 decoded " ++
    "object per non-blank line; r.rows[1].key; no r.jsonl).\n" ++
    "  outline=true | symbol=\"name\" | symbols={\"a\",\"b\"} -> {path,items={{name,first," ++
    "last}},total,text}: symbol(s) need exact def names (outline=true or grep{} first); text " ++
    "= whole definitions.\n";
/// The grep{} line of both cores.
const GREP_LINE =
    "- grep{pattern|patterns, path?, glob?, regex?=true, context?, body?, ...QueryOpts} -> " ++
    "{rows,count,more,qid,paths,total,text} (rows: {path,line,col?,text}): pattern is RE2 " ++
    "regex by default (\"a|b\" matches either); regex=false is literal (| is plain); " ++
    "patterns={\"a\",\"b\"} matches any. path = dir or 1 file; glob=\"*.zig\"; context=N; " ++
    "body=true includes whole definition; qid = hit files for read{qid=g.qid}. Zero hits: " ++
    "rows={}, count=0, total=0 (not an error).\n";
/// The check{} and tests{} lines of both cores.
const CHECK_LINES =
    "- check{paths?={...}, expect?} -> {ok,report,items,text}: project compile/lint checks " ++
    "(no paths: whole project); items={{path,line,col?,severity,message}}; no .exit field " ++
    "(read r.ok).\n" ++
    "- tests{packages?, names?, seconds?, expect?} -> {ok,passed,failed,exit,text} (+skipped," ++
    "timed_out,failures={{name,path?,line?,message}}): sync test runner (seconds? timeout, " ++
    "no job); names={\"...\"} filters tests; return {tests=t} to emit .text banners.\n";
/// The run{} line of both cores. Kept as 1 line so SHELL_CUTS drops it whole.
const RUN_LINE =
    "- run{cmd=\"str\"|{...}, timeout?, background?, expect?=\"ok\"|\"any\"|\"fail\"} -> " ++
    "{ok,exit,state,text,tail,ms,job?} (tail = last 30 lines): ok is true only when exit == 0 " ++
    "(no throw). Without timeout, >45s becomes a background job: ok=false, exit=-1, " ++
    "state=\"running\", job=J (does not abort script); pass timeout=N (<=3600s) for no job " ++
    "(timeout -> state=\"timed_out\", ok=false). Manage jobs: " ++
    "run{job=J, wait?=seconds|true, kill?} -> {state,exit?,tail,text}; bg/log waits: " ++
    "help{load=\"waits\"}.\n";
/// Lua & pattern notes of both cores (full regex syntax lives in help{load="regex"}).
const LUA_LINE =
    "Lua: fields marked ? or absent row cols (dir has no lines) can be nil -> (r.exit or \"-\"). " ++
    "Result text/rows/items/lines are never nil (no `or \"\"`/`or {}`). " ++
    "skill{load=\"name\"} -> string. Built-ins: s:trim(), s:replace(old, new) (literal), " ++
    "json.encode/decode, json.array{}.\n" ++
    "Patterns: grep{}, filter({match=...}), and re.* use linear-time RE2 regex in [=[...]=]; " ++
    "string.* and count(str, pat) use Lua % patterns (literal: s:find(\"x\", 1, true), " ++
    "count(s, \"\\n\", true)). Full regex flags & re.* API: help{load=\"regex\"}.";
/// Unified code query contract; DB/SQLite/session/scope details live behind help{db=...}.
const CORE_QUERY =
    "Shared QueryOpts (grep, files, symbols, db; where?, select?, order?, limit?, offset?, " ++
    "schema?, continue?, full?) -> {rows,count,more,qid,text}:\n" ++
    "  where: {col=v} | {col={op=v}} (ne|gt|lt|ge|le|like|contains|icontains|prefix|suffix|" ++
    "not_in|null|between, [\"in\"]|one_of={...}, ANDed); select={\"col\",...} REPLACES " ++
    "defaults; order=\"col\"|\"-col\"; limit=N; offset=N; schema=true (call before unknown " ++
    "cols); continue=r.qid (next page); full=true; guard empty with if r.rows[1] then ... or " ++
    "r:first(); read hits: read{qid=r.qid}.\n" ++
    "- files{path?=\".\", glob?, depth?, ...QueryOpts} -> {rows,count,more,qid,text}: " ++
    "recursive file/dir listing (parallel-safe); depth=1 lists direct children; " ++
    "rows:{path,mtime,kind?,depth?,lang?,lines?,bytes?,ext?} (dir lacks lines/bytes).\n" ++
    "- symbols{kind?=\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", path?, name?, glob?, " ++
    "lang?, ...QueryOpts} -> {rows,count,more,qid,text}: AST symbol query (parallel-safe, skips " ++
    "comment/string noise); defs:{path,line,end_line,name,kind,enclosing,signature,text}, " ++
    "refs:{path,line,name,enclosing,kind,text}, callers:{path,line,enclosing,callee,snippet}, " ++
    "imports:{path,line,target,kind,resolved_path}, calls:{path,line,callee,enclosing,text}.\n" ++
    "- db{target?=\"session\"|\"project\"|\"planner\"|\"ymir\"|path, from?, sql?, args?, " ++
    "of?, ...QueryOpts} -> {rows,count,more,qid?,columns?,text}: SQLite & Ymir entities " ++
    "(sessions, runs, reports, handoffs, plans, backlog, lessons, commits, procs; of= scope, " ++
    "4000B cell cap). Call help{db=\"session\"|\"project\"|\"planner\"|\"ymir\"} or " ++
    "help{load=\"db\"} FIRST for exact tables and SQL recipes (auto-deduped per session).\n";
/// The 3 waits and run management calls for roles that delegate.
fn wait_forms(comptime starter: []const u8) []const u8 {
    return "Waits (3 distinct calls; full fields/progress: help{load=\"waits\"}): " ++
        "mail: local m = wait{mail=true, seconds?=30} -> {woke,text,why?} (<=120s; " ++
        "child end = mail). children: subagent.wait{ids={...}, mail?, seconds?=30} (" ++
        starter ++ " or subagent .run IDs) -> {[id]={state,report?,verdict?,text}, woke_by?}. " ++
        "job/log: wait_for{job=J, seconds?=120} | wait_for{path, match, seconds?}. Never poll " ++
        "children (wait only when idle).\n" ++
        "Manage: subagent.status{id?} -> {...,text} | subagent.cancel{id, force?, reason?} -> " ++
        "{text}. workflow.patch/code: help{load=\"workflow\"}.";
}

/// Crisp mental-model header: VM extensions, Parallelism, Output, Errors, and Closed-World rules.
pub const DIRECT_INTRO =
    "Bounded Lua 5.4 over bare Ymir globals (no require, no os.execute/io.popen). VM " ++
    "extensions: (a) `:` calls data helpers as methods on any list, string, or tool result " ++
    "(d.map is nil; callable fields win, non-callable fields like q.count fall back to helper: " ++
    "q:count() & q:count(pred) work); parenthesize literals: ({\"a\",\"b\"}):map(f). " ++
    "(b) try(expr). (c) `..` joins strings, numbers, and booleans (\"ok=\" .. r.ok; never " ++
    "++/+, never tostring(); nil fails). (d) Raw strings [=[...]=] or [=tag[...]=tag] " ++
    "(close with BOTH ] brackets: {replace=[=e[...]=e]}; no \\ escapes, 1st \\n dropped; " ++
    "never [[...]] around ]]).\n" ++
    "Order & Output: consecutive read{}, grep{}, files{}, and symbols{} calls run in " ++
    "parallel (including inside return {...} and try(...)) until db{}, an effect, or a " ++
    "helper callback -- put all reads/searches first; effects run in order. End with " ++
    "`return { k = v, ... }`: prints sorted === k === blocks (tool -> .text, table/list -> " ++
    "TOON, nil omitted). text()/print() emit side-channel and return nil (join .. r.text, " ++
    "never .. text(r)). Minimize turns: 1 call " ++
    "per known edit, <=2 for multi-file.\n" ++
    "Errors & Stop rule: throws (missing file, refused edit, bad arg) stop at once (writes " ++
    "stay; resume{run=\"rN\", ...}). Wrap throwing calls with try(expr) (1 expr, never " ++
    "try(f, x)): ok -> value (adds ok=true if absent); err -> {ok=false, text, error, " ++
    "rows={}, items={}, lines={}}; test r.ok == false (never `not r.ok`; only plain lists " ++
    "have ok == nil; .ok on str/num throws). Failed run/check/tests default expect=\"ok\" " ++
    "(returns ok=false and stops before next effect unless you read r.ok/r.exit/r.tail). " ++
    "Pass expect=\"any\" on run/git/check/tests to continue with fields intact (never try() " ++
    "those 4; expect=\"fail\"/dry: help{load=\"expect\"}). retry{attempts=N, fn=fn, delay_ms?=0} " ++
    "retries throws/ok==false (1..10). pcall(f, x) -> ok, val catches refusals.\n" ++
    "Closed world: only listed args, finite a|b|c enums, and discovered paths/cols/tables " ++
    "exist (else throws). Sig: a? optional, a?=v default, a|b pick 1, {{...}} list, ->{a,b?}.";

/// Data helper contracts with first-class `:` chaining and copy-ready pipelines.
const DIRECT_SHAPE =
    "- Data helpers (REQUIRED -- NEVER write for/ipairs/pairs/gmatch loops or out[#out+1]=...; " ++
    "full card: help{load=\"data\"}). Always prefer `:` method chains (`xs:filter(...):map(...)" ++
    ":sort_by(...):take(10)`); free-function form (`map(xs, f)`) also works. Auto-unwrap xs: " ++
    "read{path} -> .lines, read{paths|qid|outline|symbol(s)} -> .items, grep/files/symbols/db/read{jsonl} " ++
    "-> .rows, string -> lines, try-fail -> {}. key_or_fn = \"field\" | \"a.b\" | fn(x, i).\n" ++
    "  :filter(pred) -> list. pred: {k=v} | {k={op=v}} (ANDed; contains|prefix|starts_with|" ++
    "suffix|ends_with|match|ne|lt|le|lte|gt|ge|gte|not_in, [\"in\"]|one_of|any_of={...}; " ++
    "unknown op throws) | bare {op=v} on strings ({match=\"fail|warn\"}) | fn(x, i).\n" ++
    "  :map(key_or_fn) -> list. :flat_map(key_or_fn?) -> spliced list (skips nil/{}/try-fail). " ++
    ":partition(pred?) -> {ok,err} (no pred: splits try() ok==false into err; with pred: matches " ++
    "into ok, rest into err). :or_else(val|fn) recovers nil/ok==false lazily.\n" ++
    "  :pick({\"name\",\"line\"}) -> list+receipt ({[1..n], items, total, text}): keeps named " ++
    "fields + path & line if present; strict (missing field throws; empty -> total=0); chains " ++
    "with any helper.\n" ++
    "  :sort_by(key_or_fn?, \"asc\"|\"desc\"?) (nil last, stable). :take(n|-n) or :take(n, " ++
    "offset) (1-based). :count(pred?) (on str: count(s, pat) Lua %, count(s, lit, true) " ++
    "literal). :count_by(key_or_fn?, top?) -> {{key,count}} desc. :uniq(key_or_fn?), " ++
    ":sum(key_or_fn?), keys(tbl) (sorted), values(tbl), s:split(sep?=\"\\n\"), :join(sep?=\"\\n\").\n" ++
    "  Keyed (end chain): :group_by(key_or_fn?) -> {[k]=list}, :index_by(key_or_fn) -> " ++
    "{[k]=item} (last wins), :stats(key_or_fn?) -> {count,sum,min?,max?,avg?}.\n" ++
    "  Strings support :filter, :take, :count, :split, :trim, :replace.\n" ++
    "  Chain pipeline: return grep{pattern=\"DIRECT_\", path=\"src\"}" ++
    ":filter({path={contains=\"codemode\"}}):sort_by(\"line\", \"desc\"):take(10)" ++
    ":pick({\"path\",\"line\",\"text\"})\n";
const RECIPE_READS =
    "- Batch reads (1 call): return { a = read{path=\"a\"}, slices = read{path=\"big.zig\", " ++
    "lines={{1,80},{300,380}}}, rest = read{paths={\"b\",\"c\"}}, out = read{path=\"c\", " ++
    "outline=true}, hits = grep{pattern=\"sym\", path=\"src\", body=true} } -- never split <=800L.\n";
const RECIPE_SYMBOLS =
    "- AST jump & callers (symbols{} > grep/read): local s = symbols{path=\"src\", " ++
    "name=\"fn_name\"}; local d = s.rows[1]; return { def = d, code = d and " ++
    "read{path=d.path, lines={d.line, d.end_line}}, callers = symbols{kind=\"callers\", " ++
    "name=\"fn_name\", path=\"src\"}:pick({\"path\",\"line\",\"enclosing\",\"snippet\"}) }\n";
/// The batch-run recipe of both recipe lists. Prefix `\n- Batch runs (` matches SHELL_CUTS.
const RECIPE_RUNS =
    "- Batch runs (expect=\"any\", timeout=N -> no job): return names:map(function(n) " ++
    "local r = run{cmd={\"zig\",\"build\",\"test\",\"-Dfilter=\"..n}, timeout=300, " ++
    "expect=\"any\"}; return { f = n, ok = (r.exit == 0), log = r.text:filter({match=" ++
    "\"passed|failed|FAIL\"}):take(-3):join(\" / \") } end)\n";
/// The try(expr) recipes of both recipe lists.
const RECIPE_TRY =
    "- Parallel try: return { a = try(read{path=\"src/a.zig\"}), b = try(read{path=\"src/b.zig\"}) }\n" ++
    "- Fan-out skip fail: return paths:flat_map(function(p) return try(grep{pattern=\"TODO\", " ++
    "path=p}) end):count_by(\"path\", 15)\n" ++
    "- Fan-out keep fail: local p = paths:map(function(p) return try(read{path=p}) end)" ++
    ":partition(); return { ok = p.ok:map(\"path\"), bad = p.err:map(\"error\") }\n";

/// The recipes of a role that edits.
pub const DIRECT_PATTERNS_EDIT =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    RECIPE_SYMBOLS ++
    "- Insert (never replace to insert): edit{path=p, line=N|\"N#tag\", before|after=[=edit[...]=edit]}.\n" ++
    "- Multi-edit+Verify (1 call): edit{path=p1, edits={{lines={a,b}, replace=[=e[...]=e]}, " ++
    "{line=c, after=[=e[...]=e]}}}; edit{path=p2, line=d, replace=[=e[...]=e]}; " ++
    "return { check = check{paths={p1,p2}} } -- fresh read{}/grep{} lines/\"N#tag\"; skip on docs.\n" ++
    "- Hits->files (1 call): local g = grep{pattern=\"sym\", path=\"src\"}; " ++
    "return { hits = g, files = read{qid=g.qid} }\n" ++
    "- Bulk replace-all & AST rename: edit{path=\"src/a.zig\", find=\"old\", with=\"new\"} " ++
    "(all matches in 1 file; omit expect unless guarding an exact count, or pass dry=true to " ++
    "preview) | local refs = symbols{kind=\"refs\", name=\"old_fn\", path=\"src\", glob=\"*.zig\"}; " ++
    "edit{qid=refs.qid, find=[=[\\bold_fn\\b]=], with=\"new_fn\", regex=true, kinds={\"code\"}}; " ++
    "return { check = check{paths=refs:uniq(\"path\"):map(\"path\")} }\n" ++
    RECIPE_RUNS ++
    "- Independent checks (gate on a.exit == 0): local a = run{cmd={\"zig\",\"fmt\",\"--check\"," ++
    "\"src/main.zig\"}, expect=\"any\"}; local b = check{paths={\"src/main.zig\"}, expect=\"any\"}; " ++
    "if a.exit == 0 and b.ok then git{\"add\", \"-A\"}; git{\"commit\", \"-m\", \"Fix formatting\"} " ++
    "end; return { fmt = a, check = b }\n" ++
    RECIPE_TRY ++
    DIRECT_SHAPE;

/// The recipes of a read-only role.
pub const DIRECT_PATTERNS_RO =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    RECIPE_SYMBOLS ++
    "- Hits->files & batch diff (1 call): local g = grep{pattern=\"sym\", path=\"src\"}; " ++
    "return { hits = g, files = read{qid=g.qid}, diff = git{staged=true, hunks=true} }.\n" ++
    RECIPE_RUNS ++
    "- Independent checks (gate on a.exit == 0): local a = run{cmd={\"zig\",\"fmt\",\"--check\"," ++
    "\"src/main.zig\"}, expect=\"any\"}; local b = check{paths={\"src/main.zig\"}, expect=\"any\"}; " ++
    "return { fmt = a, check = b }\n" ++
    RECIPE_TRY ++
    DIRECT_SHAPE;
pub const DIRECT_CORE_EDIT =
    "\n" ++
    "Core tools (-> table with .text unless noted string):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- edit: 2 forms (never mix) -> {ok,text,files_changed,edits_applied,changed_paths} " ++
    "(text = receipt with new N#tag refs); refusal throws and writes nothing.\n" ++
    "  positional (session-read): edit{path, lines={a,b}|{\"a#tag\",\"b#tag\"}|line=N|\"N#tag\", " ++
    "replace|before|after, edits?, seen?, force?, dry?}: lines+replace swaps inclusive a..b; " ++
    "line+before|after inserts; line+replace swaps 1 line. Whole lines (trailing \\n optional), " ++
    "no old text; replace=\"\" deletes; replace=\"\\n\" leaves 1 empty line. edits={{...}} " ++
    "batches disjoint pre-call ops in any order (applied bottom-up); later lines renumber. " ++
    "seen=true skips read check (check{}/compiler/diff lines only).\n" ++
    "  bulk (<=1 MiB/file; larger files use positional edits={...}, <=64/call):\n" ++
    "    replace-all: edit{path|paths|glob|qid, find=\"old\", with=\"new\", regex?=false, " ++
    "kinds?={\"code\"|\"comment\"|\"string\"}, expect?, dry?}: replaces every match of find with " ++
    "with (single pattern -- no steps needed).\n" ++
    "    multi-step: edit{path|paths|glob|qid, steps={{find, with, regex?, kinds?}|" ++
    "{insert, after?|before?, last?, unless?}|{delete}}, expect?, dry?}: sequential passes.\n" ++
    "    expect?=N is optional & top-level only (never inside steps); omit expect unless " ++
    "guarding an exact known count (never guess -- use dry=true to preview counts first).\n" ++
    "- write{path, content} -> string receipt (not table; creates/replaces); " ++
    "write{path, append=\"text\"}.\n" ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} | git{staged?, hunks?, base?, range?} " ++
    "-> {ok,exit,text,stdout,stderr}: argv list with no shell (git{\"add\",\"-A\"}; " ++
    "git{\"commit\",\"-m\",MSG}; git{\"mv\",a,b}; git{\"rm\",p}; git{\"push\"}; named opts follow " ++
    "list: dir, expect=\"any\") or named-key report mode (help{load=\"git\"}).\n" ++
    CHECK_LINES ++
    RUN_LINE ++
    LUA_LINE;
pub const DIRECT_CORE_RO =
    "\n" ++
    "Core read tools (-> table with .text unless noted string):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} | git{staged?, hunks?, base?, range?} " ++
    "-> {ok,exit,text,stdout,stderr}: argv list with no shell (git{\"log\",\"--oneline\",\"-n\"," ++
    "\"5\"}; git{\"diff\",\"A..B\",\"--stat\"}; git{\"show\",\"REV:PATH\"}; opts: dir, " ++
    "expect=\"any\") or named-key report mode (help{load=\"git\"}).\n" ++
    CHECK_LINES ++
    RUN_LINE ++
    LUA_LINE ++
    "\n" ++
    "Read-only role: edits, writes, and git writes are refused (including shell/io/os); report " ++
    "the needed change.";
pub const DIRECT_JIT =
    "\n" ++
    "More: stat{path}, disk_free{path?}, db{from=\"procs\"} (details: signature(\"name\")).\n" ++
    "On-demand help{} -> string (auto-deduped per session; repeat says already loaded): " ++
    "help{db=\"session\"|\"project\"|\"planner\"|\"ymir\"} | help{load=\"http\"} | " ++
    "help{topics=true} | help(\"word\") | signature(\"name\") | contract(\"name\"). " ++
    "Topics: db, db_session, db_project, db_planner, db_ymir, data, regex, expect, plan, waits, " ++
    "git, lessons, http.";
pub const DIRECT_DELEGATE_MAIN =
    "\n" ++
    "Delegation: starts return .run (str) immediately; child end = mail; task = full brief.\n" ++
    "Multi-step/lanes -> subagent.orchestrator{task, accept={...}, query|query_skip} | " ++
    "workflow.start{name|code, args?} -> {run,text} (native names: " ++
    NATIVE_WORKFLOW_NAMES ++
    "; lane = code + independent review; native args lack accept/query -- put checks/paths in " ++
    "task; help{load=\"workflow\"}).\n" ++
    "1 slice -> subagent.code|fix|docs{task, accept={...}, query|query_skip} (edits) | " ++
    "subagent.investigate|design{task, query|query_skip} (no accept) | " ++
    "subagent.review{of?=..., task} | eval{of=...} -> {run,role,text}; 2nd concurrent raw " ++
    "subagent.code from main is refused (use workflow.start or orchestrator). " ++
    "Scout first: query={{clone=r.qid}} | query_skip=\"why\". Opts: name?, model?, " ++
    "effort?=\"low\"|\"medium\"|\"high\"|\"xhigh\". Handoff: subagent.handoff{id=\"<run>\"} -> " ++
    "{text} (details: help{load=\"subagent\"}).\n" ++
    "Plan (survives folds, <=8 steps; full schema/actions: help{load=\"plan\"}): " ++
    "create: local pl = plan{title=\"...\", summary?=\"...\", steps={...}} -> {plan,id,text} " ++
    "(step 1 starts active; " ++ PLAN_STEP_FORM ++ " Never description/acceptance/check/verify). " ++
    "update: plan{step=N, state?=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\", notes?, " ++
    "checks?} (never summary/title). show: plan{action=\"show\", step?}.\n" ++
    "Ask: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}, kind?=\"choice\"|" ++
    "\"confirm\"|\"number\"|\"rank\"|\"text\"}}} -> string. " ++
    "Msg: msg{to, text} -> {resumed?,text} (resumes ended child).\n" ++
    wait_forms("workflow.start");
pub const DIRECT_MAIN_RESTRICTED =
    "\n" ++
    "Coordination: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}, " ++
    "kind?=\"choice\"|\"confirm\"|\"number\"|\"rank\"|\"text\"}}} -> string; " ++
    "local m = wait{mail=true, seconds?=30} -> {woke,text,why?}.";

pub const DIRECT_DELEGATE_ORCHESTRATOR =
    "\n" ++
    "Delegation: starts return .run (str) immediately; child end = mail; task = full brief. " ++
    "Run children via workflow.run{name|code, args?} -> {run,text} using " ++
    "subagent.code|fix|docs{task, accept={...}, query|query_skip} | " ++
    "investigate|design{task, query|query_skip} | review{of?=..., task} | eval{of=...} -> " ++
    "{run,role,text} (help{load=\"workflow\"|\"subagent\"}). Scout: query={{clone=r.qid}} | " ++
    "query_skip=\"why\". Handoff: subagent.handoff{id=\"<run>\"} -> {text}. " ++
    "Msg: msg{to?=parent, text} -> {resumed?,text}.\n" ++
    wait_forms("workflow.run") ++ "\n" ++
    done_guidance(.orchestrator);

/// The tail of a subagent or an oracle: only the calls that report back to its caller.
pub const DIRECT_SUBAGENT =
    "\n" ++
    "Session: msg{to?=parent, text} -> {resumed?,text} | " ++
    "local m = wait{mail=true, seconds?=30} -> {woke,text,why?} | " ++
    "wait_for{job=J, seconds?=120} (help{load=\"waits\"}).";
pub const DIRECT_SUBAGENT_REPORT = DIRECT_SUBAGENT ++ "\n" ++ done_guidance(.generic);
pub const DIRECT_ORACLE = DIRECT_SUBAGENT;
