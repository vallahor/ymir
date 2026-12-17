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

/// Concise copy-ready `done{}` examples for agents that must finish with `done{}`.
pub fn done_guidance(profile: DoneProfile) []const u8 {
    return switch (profile) {
        .generic => "End work with done{} in codemode (flat top-level fields, never " ++
            "result={...}; host fills checks, red_green, git, not_checked):\n" ++
            "  -- pass: done{status=\"pass\", summary=\"what changed and verified\"} (a pass of " ++
            "a run that changed files needs at least 1 check with exit 0 and no check with " ++
            "another exit: the host takes the checks, tests and commands that this run " ++
            "recorded; if an earlier command exited non-zero and a different final check " ++
            "passed, pass explicit checks={{cmd=\"...\", exit=0}}; with no passing check, use " ++
            "status=\"issues\" with not_checked)\n" ++
            "  -- issues/blocked: done{status=\"issues\", summary=\"...\", issues={\"...\"}, " ++
            "not_checked={\"...\"}} | done{status=\"blocked\", summary=\"what stops you and " ++
            "what you need\"}",
        .orchestrator => "End work with done{} in codemode after all children finish " ++
            "(flat top-level fields, never result={...}; host fills checks, red_green, " ++
            "git, not_checked):\n" ++
            "  -- pass: done{status=\"pass\", summary=\"slices merged, verdicts, checks\"}\n" ++
            "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
            "issues={\"...\"}} | done{status=\"blocked\", " ++
            "summary=\"what stops you and what you need\"}",
        .task => |kind| switch (kind) {
            .code, .integrate, .docs => "End work with done{} in codemode (flat top-level " ++
                "fields, never result={...}; host fills checks, red_green, git, not_checked):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"implemented X; verified Y\"} (a " ++
                "pass of a run that changed files needs at least 1 check with exit 0 and no " ++
                "check with another exit: the host takes the checks, tests and commands that " ++
                "this run recorded; if an earlier command exited non-zero and a different final " ++
                "check passed, pass explicit checks={{cmd=\"...\", exit=0}}; with no passing " ++
                "check, use status=\"issues\" with not_checked)\n" ++
                "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
                "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
                "summary=\"what stops you and what you need\"}",
            .fix => "End work with done{} in codemode (flat top-level fields, never " ++
                "result={...}; host fills checks, git, not_checked):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"fixed X\", cause=\"root cause\", " ++
                "red_green={\"<test name>\"}, checks={{cmd=\"...\", exit=0}}}\n" ++
                "  -- issues/blocked: done{status=\"issues\", summary=\"...\", " ++
                "issues={\"...\"}, not_checked={\"...\"}} | done{status=\"blocked\", " ++
                "summary=\"what stops you and what you need\"}",
            .review => "End review with done{} in codemode (never plain text alone; flat " ++
                "top-level fields, never result={...}; always include " ++
                "verdict=\"approve\"|\"changes\"):\n" ++
                "  -- approve: done{status=\"pass\", verdict=\"approve\", " ++
                "summary=\"verified diff; no blockers\", " ++
                "notes={{text=\"...\", owner=\"reviewer\"}}}\n" ++
                "  -- changes: done{status=\"pass\", verdict=\"changes\", " ++
                "summary=\"1 blocker\", " ++
                "blockers={{path=\"src/a.zig\", line=12, why=\"...\"}}}\n" ++
                "  -- blocked: done{status=\"blocked\", summary=\"what stopped the review\"}",
            .investigate => "End work with done{} in codemode (flat top-level fields, " ++
                "never result={...}):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"short answer\", " ++
                "answer=\"full answer\", " ++
                "findings={{path=\"src/a.zig\", line=12, claim=\"...\", evidence=\"...\"}}}\n" ++
                "  -- blocked: done{status=\"blocked\", summary=\"what stops you\"}",
            .design => "End work with done{} in codemode (flat top-level fields, " ++
                "never result={...}):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"wrote design doc\", " ++
                "doc_path=\"docs/x.md\", " ++
                "slices={{title=\"slice 1\", accept=\"check passes\", " ++
                "files={\"src/a.zig\"}}}}\n" ++
                "  -- blocked: done{status=\"blocked\", summary=\"what stops you\"}",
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
                "rework={{criterion=\"1\", hint=\"...\"}}}",
            .summarize => "End summary with done{} in codemode (flat top-level fields, " ++
                "never result={...}):\n" ++
                "  -- pass: done{status=\"pass\", summary=\"...\", doing=\"...\", " ++
                "done_since={{item=\"...\", evidence=\"<item id>\"}}, blockers={}, " ++
                "decisions_needed={}, next={}, cursor=\"<cursor>\"}",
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

/// The result shapes of read{}, the same lines in the edit and the read-only core: one line
/// for each mode, with the exact fields of its result.
const READ_SHAPES =
    "a table; its fields depend on the mode, and every mode has .text, the printable " ++
    "form:\n" ++
    "  read{path=\"a\"} -> {path,content,text,lines,total,first,last}: content = the raw " ++
    "file text (1 string); lines = the list of the raw line strings (the lines= argument " ++
    "is the range to read; the .lines field is the result); total = the line count of the " ++
    "file; first/last = the range shown; text = the numbered view with the N#tag line refs " ++
    "that an edit takes. A whole file up to 800 lines (a very large file is cut earlier, " ++
    "with a notice); for more, pass lines={a,b} (1-based, inclusive) or tail=N (the last N " ++
    "lines, max 2000).\n" ++
    "  read{paths={\"a\",\"b\"}} | read{qid=g.qid} -> " ++
    "{items={{path,content,text,total,first,last}},paths,text}: 1 item per file, up to 400 " ++
    "lines each.\n" ++
    "  read{path=\"f.json\", json=true} -> {data,json,text}: data = the decoded value " ++
    "(r.data.key).\n" ++
    "  read{path=\"f.jsonl\", jsonl=true} -> {rows,items,text}: rows and items are the " ++
    "same list, at the top level of the result, with 1 decoded object per non-blank line " ++
    "(r.rows[1].key; there is no r.jsonl field).\n" ++
    "  read{path=\"a.zig\", outline=true} | read{path=\"a.zig\", symbol=\"name\"} | " ++
    "read{path=\"a.zig\", symbols={\"a\",\"b\"}} -> " ++
    "{path,items={{name,first,last}},total,text}: outline lists the definitions of the " ++
    "file with their line ranges; symbol and symbols put the whole definitions in text.\n";
/// The Lua notes, the same lines in the edit and the read-only core. text(r) prints r and
/// returns nil, so it is never an operand of `..`.
const LUA_LINE =
    "Lua: .. to join (never ++/+, never tostring()): strings, numbers and booleans join as " ++
    "they are (\"n=\" .. 3, \"ok=\" .. r.ok). nil does not join: a field with ? in its " ++
    "shape (exit?, col?, tool?) can be nil, and a field of a row can be nil when the row " ++
    "has no such value (a \"dir\" row of files has no lines), so test it first or write " ++
    "(r.exit or \"-\"). The text and list fields of a tool result are never nil: non-nil " ++
    "text/tail/rows/paths/lines/items (no `or \"\"`/`or {}`). text(r) prints r and returns " ++
    "nil: never `.. text(r)`, join `.. r.text`.\n" ++
    "2 return values, not a table: local m, why = wait{mail=true} gives m = the mail text, " ++
    "or m = nil and why = the reason. skill{load=\"name\"} returns a string.\n" ++
    "Long strings: [=[...]=] or tagged [=tag[...]=tag] hold multiline text, code and regex " ++
    "100% raw: no \\ escapes, quotes and newlines stay as written, and 1 newline right " ++
    "after the opener is dropped. The closer repeats the tag of the opener: [=edit[ opens, " ++
    "]=edit] closes. Pick a tag that the text does not hold (like [=edit[ or [=wf[), so " ++
    "brackets inside the text are safe; avoid [[...]] when the text holds ]].";
/// The rules that both cores end with: discovery first, how to read a signature, the stop rule
/// of a failed call, and the forms that models got wrong most.
const NOTES_LINE =
    "\n" ++
    "Strict API -- discover, never guess (closed world: NOTHING exists beyond what is " ++
    "listed or discovered): every built-in accepts ONLY its documented args, closed enum " ++
    "values (`a|b|c` sets are finite -- no aliases or unlisted words exist), exact listed " ++
    "built-in DB/table names (NO other built-in DBs or readable tables exist), and exact " ++
    "columns/return fields returned by schema=true/signature/contract (unknown " ++
    "args/values/tables/columns throw). Before using any unlisted option, enum value, " ++
    "table, column, or complex recipe, call signature(\"name\"), contract(\"name\"), " ++
    "help{load=\"<topic>\"}, query{db=..., schema=true}, or grep{}. Leverage your context " ++
    "to make decisions directly; NEVER guess unverified file paths, filenames, or symbols " ++
    "-- pass an existing folder to grep{pattern=..., path=\"dir\"} or list it first with " ++
    "query{from=\"files\", path=\"dir\", depth=1} / query{from=\"symbols\", ...} (repeated " ++
    "missing-path guesses trigger enforcement).\n" ++
    "How to read a signature: `a?` is optional; `a?=v` is optional with the default v; " ++
    "`a|b` means give exactly 1 of them; `{{...}}` is a list of tables; `-> {a,b?}` names " ++
    "the exact fields of the result table (b? can be nil).\n" ++
    "Stop rule: run/check/tests default to expect=\"ok\": a failed call (ok=false) still " ++
    "returns its result, and the script stops before the next effect (an edit, a write, a " ++
    "command) unless the script read r.ok, r.exit or r.tail of that result first; a read " ++
    "of 1 of them means that you handle the failure. expect=\"any\": a failure is a normal " ++
    "result and nothing stops; use it to run independent checks in 1 script and return all " ++
    "of them. expect=\"fail\": a success is the error. More: help{load=\"expect\"}.\n" ++
    "Errors: a call that throws stops the script. 2 forms keep the script going; select " ++
    "the form by the tool.\n" ++
    "  try(expr), for a read, a grep, a query, a helper or a fan-out. It takes exactly 1 " ++
    "expression: try(read{path=\"a\"}) or try(f(x)), never a function with its arguments " ++
    "(try(f, x) throws). When the expression succeeds, try returns its value: a tool " ++
    "result table that has no ok field gets ok=true, and a list, a string or a number " ++
    "comes back unchanged. When the expression throws, try returns the failure table " ++
    "{ok=false, text, error, rows={}, items={}, lines={}}: text and error hold the whole " ++
    "error message with its \"Next step:\" hints. Test a failure with r.ok == false, never " ++
    "with `not r.ok`: a plain list or a string has ok == nil, so `not r.ok` is also true " ++
    "for a success, and .ok on a number throws. flat_map reads a failure table as its " ++
    "empty rows, so a failed item adds nothing. Reads inside try(...) and inside a `return " ++
    "{ ... }` table still run in parallel. try does not catch an engine limit or a host " ++
    "stop. A try(...) call as the last statement prints nothing: return its result " ++
    "(`return try(...)`, or a field of the `return { ... }` table).\n" ++
    "  expect=\"any\", for run, git, check and tests: the failed result keeps exit, tail " ++
    "and ms. Do not use try on these 4: a failed run or git inside try loses exit, tail " ++
    "and ms, and a failed check or tests call does not throw, so try changes nothing " ++
    "there: the call still returns ok=false, and the stop rule still applies when the " ++
    "script does not read r.ok.\n" ++
    "  pcall(f, x) -> ok, value is the plain Lua form for a function with its arguments; " ++
    "it also takes a refusal.\n" ++
    "Other forms: re.match(s, regex) -> the match, or its captures | nil; re.find(s, " ++
    "regex) -> start, end | nil; re.find_all(s, regex) -> list of matches; s:trim(); " ++
    "s:replace(old, new) replaces literal text; json.encode(v) -> string; json.decode(s) " ++
    "-> value; json.array{} is an empty JSON array; io/os/setmetatable work, never shell " ++
    "out (os.execute/io.popen).";
/// The query lines of both cores: the entity mode, then the SQLite mode with the names of the
/// Ymir databases, then transcript{}.
const CORE_QUERY =
    "- query has 2 modes; never mix their names. rows = a list of row tables keyed by " ++
    "column name (r.rows[1].path); count = the number of rows; more = true when rows " ++
    "remain.\n" ++
    "  Mode 1, entities (plural names, no db=): " ++
    "query{from=\"files\"|\"symbols\"|\"refs\"|\"callers\"|\"commits\"|\"requests\"|\"repor" ++
    "ts\"|\"sessions\"|\"handoffs\"|\"backlog\"|\"lessons\"|\"runs\", schema?, path?, " ++
    "glob?, where?, select?, order?, limit?, depth?, full?} -> {rows,count,more,qid,text} " ++
    "(strict arg/entity sets -- never invent unlisted flags like all=true or unlisted " ++
    "entities). qid = a handle of the result: query{continue=r.qid} gives the next page, " ++
    "query{from=r.qid, where=...} refines it, read{qid=r.qid} reads its files. The same " ++
    "closed set also has \"plans\"|\"steps\"|\"events\"|\"mail\"|\"decisions\" (Ymir " ++
    "data), \"imports\"|\"calls\" (code), " ++
    "\"diff\"|\"hunks\"|\"blame\"|\"status\"|\"branches\"|\"symbol_history\" (version " ++
    "history) and \"json\"|\"jsonl\"|\"toml\"|\"csv\"|\"logs\" (files); " ++
    "signature(\"query\") gives the full closed list, and an unknown name throws with the " ++
    "valid names.\n" ++
    "    schema=true: query{from=\"runs\", schema=true} prints every column, the default " ++
    "columns and the relations of the entity; call it before a select or a where on " ++
    "columns that you do not know.\n" ++
    "    where: {col=v} exact; {col={op=v}} with op " ++
    "ne|gt|lt|ge|le|like|contains|icontains|prefix|suffix|not_in|null|between, and " ++
    "[\"in\"]={...} (in is a Lua keyword); every key must hold: where={state=\"open\", " ++
    "text={contains=\"[ui]\"}}.\n" ++
    "    select={\"col\", ...} REPLACES the default columns: the rows then hold ONLY the " ++
    "selected columns, so name every column that you read later " ++
    "(select={\"id\",\"model\"}, then r.rows[1].model). Column names are bare: " ++
    "select={\"model\"}, never \"runs.model\".\n" ++
    "    order=\"col\"|\"-col\"|\"col desc\": \"col\" is ascending; \"-col\" and \"col " ++
    "desc\" are descending. limit=N is the most rows.\n" ++
    "    files: path=\"dir\" is the folder; depth=1 lists dir (its direct children only); " ++
    "glob=\"**/*.zig\" filters the names; rows: " ++
    "{path,kind,depth,mtime,lang?,lines?,bytes?,ext?}, kind is \"file\"|\"dir\" (a \"dir\" " ++
    "row has no lines and no bytes). refs: where={name=\"...\"}. symbol_history: top-level " ++
    "symbol=\"name\" and path, not a where. handoffs: where={run=ID}, full=true (full=true " ++
    "keeps long cells whole).\n" ++
    "  Mode 2, SQLite (singular table names, db= is required): " ++
    "query{db=\"project\"|\"planner\"|\"ymir\"|\"session\"|\"<session_or_run_id>\", " ++
    "schema=true|sql=...|from=\"<table>\"} -> {columns,rows,count,more,text}: schema=true " ++
    "prints the tables and the columns of that DB; sql=\"SELECT ...\" runs 1 read-only " ++
    "SELECT (limit?=200, max 2000); from=\"<table>\" takes where/select/order/limit as " ++
    "Mode 1 does, on 1 table (CLOSED WORLD: ONLY these 4 built-in DBs and ONLY these " ++
    "listed singular tables exist -- NOTHING else exists or is readable in these DBs; " ++
    "ALWAYS call schema=true before any sql= and use ONLY its exact columns, never guess " ++
    "column names -- project: " ++
    "event|kv|lesson|mail|run|run_result|run_summary|run_test|setting; planner: " ++
    "criterion|decision|entry|link|plan|plan_seq|run_verdict|step [no table has the name " ++
    "planner, backlog or requests: use Mode 1 from=\"backlog\"|\"requests\"]; ymir: " ++
    "ask_log|kv|model_price|queue|usage_ledger; session: " ++
    "agent_message|event|inbox|item|meta|policy_event|provider_request|queue|setting)\n" ++
    "- transcript{id?=\"session\", last?, limit?=50, grep?, " ++
    "role?=\"user\"|\"assistant\"|\"toolResult\", tool?} -> " ++
    "{items={{n,at,role,tool?,is_error,text}},more,text}: the messages of this session " ++
    "(id=\"session\") or of the session or run with that id; last=N gives the newest N " ++
    "messages; grep=\"text\" keeps the messages that hold that literal, case-sensitive " ++
    "text; role and tool keep 1 role or the calls of 1 tool; item.tool is nil on a message " ++
    "with no tool call (a user message). It is a function: there is no SQL table named " ++
    "transcript or messages.\n";
/// The 3 waits and the run management calls, for the roles that delegate. `starter` is the
/// workflow call of the role: subagent.wait takes the `.run` id that it returns.
fn wait_forms(comptime starter: []const u8) []const u8 {
    return "Waits (strict; card: help{load=\"waits\"}): 3 different calls; select by what you " ++
        "wait for.\n" ++
        "  mail: local m, why = wait{mail=true, seconds?=30} -> 2 values, never a table: m = " ++
        "the mail text, or m = nil and why = the reason. It returns when mail comes (the end " ++
        "of a child is mail) or after seconds (max 120); wait{seconds=N} alone is the same " ++
        "call.\n" ++
        "  children: subagent.wait{ids={...}, mail?, seconds?=30} (subagent or " ++
        starter ++
        " .run IDs) -> {[id]={id,state,phase?,reason?,report?,verdict?,text}, notice?, " ++
        "woke_by?, mail?}: it returns when ANY listed run ends or after seconds (max 120); " ++
        "w[id].text is the printable status of that run, and w[id].report is there after its " ++
        "end. mail=true also returns on mail; woke_by is \"mail\"|\"run\"|\"timeout\" " ++
        "(wait{runs=...} is workflow code only).\n" ++
        "  a background job or a log file: wait_for{job=J, seconds?=120} or wait_for{path, " ++
        "match, seconds?} -> {found,reason,seconds,line?,tail,text,exit?} " ++
        "(max_seconds/idle_seconds require progress regex).\n" ++
        "Never poll children (completions arrive as pushed mail): do not call a wait or " ++
        "subagent.status in a loop to watch a child. Do your own work, and call a wait only " ++
        "when no work is left before a child ends.\n" ++
        "Manage: subagent.status{id?} -> {...,text} (the status of 1 run, or the live runs " ++
        "with no id) | subagent.cancel{id, force?, reason?} -> {text}; workflow.patch{run, " ++
        "code} keeps the finished steps identical; workflow code has the pure data helpers " ++
        "(filter, map, count, sort_by, ...).";
}
/// The codemode description: the output and order model, fill-in-the-blank turn-saving recipes,
/// the contracts of the core tools, the discovery pointer, and the role tails.
pub const DIRECT_INTRO =
    "Bounded Lua 5.4 over bare Ymir globals (no require, no shell-outs via " ++
    "os.execute/io.popen).\n" ++
    "Output: end the script with `return { key = value, ... }`: each key prints as its own " ++
    "block under `=== key ===`, sorted by key name (alphabetical, not the order that you " ++
    "wrote). A tool result prints its .text, a table or list prints as a TOON table, a " ++
    "string or number prints as it is, and a nil value prints nothing. `return r` prints 1 " ++
    "value. text(a, b, ...) and print(...) are side-channel emitters: they add their " ++
    "values to the output at once, before the returned value, and they return nil; use " ++
    "them for a note in the middle of a script, never as a value.\n" ++
    "Order: read-only calls (read, grep, query) can run in parallel and give the same " ++
    "results as in sequence, so put every read that you can name in 1 script. Effects (an " ++
    "edit, a write, a command, a commit) run in script order. A call that throws (a " ++
    "refused edit, a missing file, an unknown argument) stops the script at once: the " ++
    "later lines do not run, and the writes that finished stay (no rollback). A failed " ++
    "command, check or test run does not throw: it returns ok=false, and it stops the " ++
    "script only before the next effect, and only when the script did not read r.ok, " ++
    "r.exit or r.tail and the call had no expect=\"any\" (the stop rule is below). " ++
    "try(expr) and expect=\"any\" keep a script going after a failure (Errors, below). " ++
    "Minimize turns: 1 call per known edit, <=2 for multi-file.";

/// The data helpers of both recipe lists: the contract of each helper, then whole pipelines
/// that a model copies and adapts.
const DIRECT_SHAPE =
    "- Data helpers (REQUIRED -- NEVER write manual for/ipairs/pairs/gmatch loops or " ++
    "`out[#out+1]=...` accumulators to filter, map, collect/flatten, count, rank, slice, " ++
    "sum, deduplicate, index, or format rows/lines). xs is a list or a tool result: a tool " ++
    "result unwraps to its rows/items/lines, a string to its lines. Each helper returns a " ++
    "new value; return tables directly for TOON output. key_or_fn is a field name, a " ++
    "nested path \"a.b\", or function(x, i). Full card: help{load=\"data\"}.\n" ++
    "  filter(xs, pred) -> list. pred: {field=value} exact | {field={op=value}} with op " ++
    "contains|prefix|suffix|match|ne|lt|le|gt|ge (match is a regex) | " ++
    "{field={[\"in\"]={\"a\",\"b\"}}} for 1 value of a list (in is a Lua keyword, so the " ++
    "key takes [\"in\"]; never one_of: an unknown op matches nothing and gives {} with no " ++
    "error) | function(x, i) -> boolean. filter(r.text, {match=\"fail|warn\"}) -> the " ++
    "matching lines.\n" ++
    "  first(xs, pred?) -> 1 item | nil. map(xs, key_or_fn) -> list (a nil result is left " ++
    "out). flat_map(xs, key_or_fn?) -> list with each inner list spliced in (nil and {} " ++
    "add nothing).\n" ++
    "  pick(xs, {\"name\",\"line\"}) -> {items,total,text}: a printable result, not a " ++
    "plain list: p.items[1].name is a field, p[1] is nil; items hold only the named " ++
    "fields, plus path and line when the row has them; the other helpers unwrap it -- pick " ++
    "is strict: a field that no row has throws and names the valid fields, so check " ++
    "keys(xs[1]) or schema=true first, or use map.\n" ++
    "  sort_by(xs, key_or_fn?, \"asc\"|\"desc\"?) -> list (default \"asc\"). take(xs, n) " ++
    "-> the first n; take(xs, -n) -> the last n; take(xs, n, offset) -> n items from item " ++
    "offset (1-based).\n" ++
    "  count(xs) -> integer; count(xs, pred) -> the number of matches; count(str, pat) " ++
    "counts a Lua pattern; count(str, s, true) counts the literal text s.\n" ++
    "  count_by(xs, key_or_fn?, top?) -> list of {key,count}, highest count first; " ++
    "count_by(names, 15) counts the values of a plain list.\n" ++
    "  group_by(xs, key_or_fn) -> {[key]=list}. index_by(xs, key_or_fn) -> {[key]=item} " ++
    "(the last item wins). uniq(xs, key_or_fn?) -> list with the first item of each key.\n" ++
    "  sum(xs, key_or_fn?) -> number. stats(xs, key_or_fn?) -> {count,sum,min?,max?,avg?} " ++
    "(an empty list gives only count=0 and sum=0).\n" ++
    "  keys(tbl) -> sorted list of the keys. values(tbl) -> list. split(s, sep?=\"\\n\") " ++
    "-> list (sep is literal text). join(xs, sep?=\"\\n\") -> string. re.find_all(s, " ++
    "regex) -> list of matches.\n" ++
    "  Fan-out/collect (no ipairs or out[#out+1] loops): flat_map(xs, function(x) return " ++
    "try(filter(fn(x), ...)) end) -- a failed item adds nothing; pcall(fn, x) -> ok, value " ++
    "stays for a function with its arguments\n" ++
    "  With a tool call: return count_by(try(grep{pattern=\"TODO\", path=\"src\"}), " ++
    "\"path\", 15) | return take(sort_by(try(query{from=\"files\", path=\"src\"}), " ++
    "\"lines\", \"desc\"), 10)\n" ++
    "  Top-N/rank/slice: return count_by(r, \"kind\", 15) | return take(sort_by(r, " ++
    "\"lines\", \"desc\"), 15) | return take(r, -10)\n" ++
    "  Nested JSONL+count: local xs = filter(flat_map(filter(r, {role=\"assistant\"}), " ++
    "\"content\"), {type=\"toolCall\"}); return map(xs, function(x, i) return {n=i, " ++
    "lines=count(x.code,\"\\n\")+1, bytes=#x.code} end)\n";
pub const DIRECT_PATTERNS_EDIT =
    "\n" ++
    "Recipes (1 call each):\n" ++
    "- Batch reads: return { a = read{path=\"a\"}, rest = read{paths={\"b\",\"c\"}}, hits " ++
    "= grep{pattern=\"sym\", path=\"src\", body=true} } -- read{path} is a whole file " ++
    "(<=800L, omit lines), read{paths} is <=400L each, body=true gives each hit with its " ++
    "whole definition; never split a <=800L file across slices.\n" ++
    "- Insert (never replace to insert): edit{path=p, line=N|\"N#tag\", " ++
    "before|after=[=edit[...]=edit]}.\n" ++
    "- Edit+Verify: edit{path=p, edits={{lines={a,b}, replace=[=edit[...]=edit]}}}; return " ++
    "{ check = check{paths={p}} } -- lines={a,b} or {\"a#tag\",\"b#tag\"} from a fresh " ++
    "read{} (no seen=true needed; 2-hex #tag verifies content and must be copied verbatim " ++
    "from fresh read{}/grep{}, never from memory); add seen=true only when lines come from " ++
    "check{}/compiler/diff/prompt without a fresh read{}; skip check on docs.\n" ++
    "- Hits->files (qid): local g = grep{pattern=\"sym\", path=\"src\"}; return { hits = " ++
    "g, files = read{qid=g.qid} }; bulk: edit{qid=g.qid, steps={{find=\"old\", " ++
    "with=\"new\"}}, expect=N}.\n" ++
    "- Multi-file: edit{glob=\"src/**/*.zig\", steps={{find=\"old\", with=\"new\"}}, " ++
    "expect=N}; return { tests = tests{names={\"...\"}} }.\n" ++
    "- Batch runs (expect=\"any\": no failure stops the script, and each result keeps exit " ++
    "and tail): return map(names, function(n) local r = run{cmd={\"zig\", \"build\", " ++
    "\"test_server_unit\", \"-Dfilter=\" .. n}, expect=\"any\"}; return {filter = n, ok = " ++
    "r.ok, exit = r.exit, tail = r.tail} end)\n" ++
    "- Independent checks (expect=\"any\": both run, and both reports print): local a = " ++
    "run{cmd={\"zig\", \"fmt\", \"--check\", \"src/main.zig\"}, expect=\"any\"}; local b = " ++
    "check{paths={\"src/main.zig\"}, expect=\"any\"}; if a.ok and b.ok then git{\"add\", " ++
    "\"-A\"}; git{\"commit\", \"-m\", \"Fix formatting\"} end; return {fmt = a, check = " ++
    "b}\n" ++
    "- Independent sections (try(expr): a failed part gives its error text, and the other " ++
    "parts still print; the reads run in parallel): return { a = " ++
    "try(read{path=\"src/a.zig\"}), b = try(query{from=\"runs\", limit=5}) }\n" ++
    "- Fan-out that skips the failures: return flat_map(paths, function(p) return " ++
    "try(filter(read{path=p}, {match=\"TODO\"})) end)\n" ++
    "- Fan-out that keeps the successes and the failures (test res.ok == false, never `not " ++
    "res.ok`): local m = map(paths, function(p) return {path=p, res=try(read{path=p})} " ++
    "end); return { lines = flat_map(m, \"res\"), failed = map(filter(m, function(x) " ++
    "return x.res.ok == false end), function(x) return {path=x.path, why=x.res.text} end) " ++
    "}\n" ++
    DIRECT_SHAPE ++
    "- Recover (writes stay): resume{run=\"rN\", ...}.";

pub const DIRECT_PATTERNS_RO =
    "\n" ++
    "Recipes (1 call each):\n" ++
    "- Batch reads: return { a = read{path=\"a\"}, rest = read{paths={\"b\",\"c\"}}, hits " ++
    "= grep{pattern=\"sym\", path=\"src\", body=true} } -- read{path} is a whole file " ++
    "(<=800L, omit lines), read{paths} is <=400L each, body=true gives each hit with its " ++
    "whole definition; never split a <=800L file across slices.\n" ++
    "- Hits->files (qid): local g = grep{pattern=\"sym\", path=\"src\"}; return { hits = " ++
    "g, files = read{qid=g.qid} }.\n" ++
    "- Batch runs (expect=\"any\": no failure stops the script, and each result keeps exit " ++
    "and tail): return map(names, function(n) local r = run{cmd={\"zig\", \"build\", " ++
    "\"test_server_unit\", \"-Dfilter=\" .. n}, expect=\"any\"}; return {filter = n, ok = " ++
    "r.ok, exit = r.exit, tail = r.tail} end)\n" ++
    "- Independent checks (expect=\"any\": both run, and both reports print): local a = " ++
    "run{cmd={\"zig\", \"fmt\", \"--check\", \"src/main.zig\"}, expect=\"any\"}; local b = " ++
    "check{paths={\"src/main.zig\"}, expect=\"any\"}; return {fmt = a, check = b}\n" ++
    "- Independent sections (try(expr): a failed part gives its error text, and the other " ++
    "parts still print; the reads run in parallel): return { a = " ++
    "try(read{path=\"src/a.zig\"}), b = try(query{from=\"runs\", limit=5}) }\n" ++
    "- Fan-out that skips the failures: return flat_map(paths, function(p) return " ++
    "try(filter(read{path=p}, {match=\"TODO\"})) end)\n" ++
    "- Fan-out that keeps the successes and the failures (test res.ok == false, never `not " ++
    "res.ok`): local m = map(paths, function(p) return {path=p, res=try(read{path=p})} " ++
    "end); return { lines = flat_map(m, \"res\"), failed = map(filter(m, function(x) " ++
    "return x.res.ok == false end), function(x) return {path=x.path, why=x.res.text} end) " ++
    "}\n" ++
    DIRECT_SHAPE ++
    "- Recover a stopped read script: resume{run=\"rN\"}.";
pub const DIRECT_CORE_EDIT =
    "\n" ++
    "Core tools (call -> result; a result is a table with .text unless its line says " ++
    "string):\n" ++
    "- read{path|paths|qid, lines?={a,b}, tail?, json?|jsonl?, symbol?|symbols?, outline?} " ++
    "-> " ++
    READ_SHAPES ++
    "- grep{pattern|patterns, path?, glob?, regex?=true, context?, body?} -> " ++
    "{rows,paths,qid,total,text} (rows: {path,line,col?,text}; regex=false for literal " ++
    "text, no |): pattern is a regex by default (\"a|b\" matches a or b); with regex=false " ++
    "it is literal text and | is a plain character; patterns={\"a\",\"b\"} matches any of " ++
    "them; path = the folder or the 1 file to search; glob=\"*.zig\" filters the file " ++
    "names; context=N adds N lines around each hit to text; body=true adds the whole " ++
    "definition around each hit. rows = 1 row per hit (line is a number, text is the " ++
    "matching line); paths = the files with a hit; total = the number of hits (no hit: " ++
    "rows={} and total=0, not an error); qid = a handle of the hit files " ++
    "(read{qid=g.qid}).\n" ++
    CORE_QUERY ++
    "- edit has 2 forms; never mix their keys in 1 call (no mix positional vs steps). Both " ++
    "return {ok,text,files_changed,edits_applied,changed_paths}: text = the receipt, with " ++
    "the changed lines and their new N#tag refs. A refused edit throws and writes no " ++
    "file.\n" ++
    "  positional, on lines of a file that this session read: edit{path, " ++
    "lines={a,b}|{\"a#tag\",\"b#tag\"}|line=N|\"N#tag\", replace|before|after, edits?, " ++
    "seen?, force?}. lines={a,b} with replace swaps the inclusive range a..b; line=N with " ++
    "before|after inserts and replaces nothing; line=N with replace swaps 1 line. No old " ++
    "text is passed. The new text is whole lines, and its last newline is optional " ++
    "(replace=\"x\" equals replace=\"x\\n\"). replace=\"\" deletes the range; " ++
    "replace=\"\\n\" leaves 1 empty line in its place. \"N#tag\" = the line number and the " ++
    "2-hex tag that read{} and grep{} print; the tag also proves that the line still has " ++
    "that content. edits={{line|lines, replace|before|after}, ...} batches several ops on " ++
    "1 file in 1 call: every line number is a line of the file before the call, the ops " ++
    "can come in any order (the runtime applies them bottom-up), and their ranges must not " ++
    "overlap. After an edit, the later lines of that file have new numbers: take them from " ++
    "the receipt or from a new read{}. seen=true skips the read-history check: only for " ++
    "line numbers from check{}/compiler/diff output that no read{} gave. force=true " ++
    "accepts an edit that the syntax guard refuses.\n" ++
    "  bulk find/replace: edit{path|glob|qid, steps={{find,with,regex?=false}}, expect=N, " ++
    "dry?}. find is literal text unless its step has regex=true; with is the new text; " ++
    "every match in every target file changes. expect=N is a top-level key, not a key of a " ++
    "step: N = the total number of changes of all steps in all files; with another total " ++
    "the call throws and writes no file. dry=true shows the changes and writes nothing.\n" ++
    "- write{path, content} -> string (the receipt, e.g. \"Created p (5 lines)\"; not a " ++
    "table): makes the file or replaces the whole file. write{path, append=\"text\"} adds " ++
    "to its end.\n" ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} -> {ok,exit,text,stdout,stderr}: the " ++
    "git command line as a list of strings with the subcommand first, no shell " ++
    "(git{\"add\",\"-A\"}; git{\"commit\",\"-m\",MSG}; git{\"mv\",a,b}; git{\"rm\",p}; " ++
    "git{\"push\"}); named options can follow the list in the same table: " ++
    "git{\"log\",\"--oneline\",\"-n\",\"5\", dir=\"sub/repo\", expect=\"any\"}; dir = the " ++
    "repository folder (default: the working directory); a failed git stops the script: " ++
    "expect=\"any\" returns it as {ok=false,exit,text} and the script goes on, pcall(git, " ++
    "{...}) takes a refusal; report (named keys only, no list): git{} | git{staged=true, " ++
    "hunks=true} | git{base?, range?=\"A..B\", paths?={...}, log?=5} -> string: branch, " ++
    "status, log and diff stat (hunks=true adds the patches)\n" ++
    "- check{paths?={...}, expect?} -> {ok,report,items,text}: the compile and lint check " ++
    "of the project (no paths: the whole project); ok = true when clean; items = " ++
    "{{path,line,col?,severity,message}}; report and text = the printable report; a check " ++
    "result has no .exit field: read r.ok. tests{packages?, names?, expect?} -> " ++
    "{ok,passed,failed,exit,text}: the test runner of the project; names={\"...\"} selects " ++
    "tests by name, packages={\"...\"} by package; ok = true for a pass; passed and failed " ++
    "are counts; exit = the exit code of the test command (exit_code is the same number); " ++
    "the result also has skipped, timed_out and failures={{name,path?,line?,message}} " ++
    "(expect?=\"ok\"|\"any\"|\"fail\"; emit .text, not only .ok/counts, to keep " ++
    "verification banners: return { tests = t } prints t.text)\n" ++
    "- run{cmd=\"str\"|{...}, timeout?, background?, expect?=\"ok\"|\"any\"|\"fail\"} -> " ++
    "{ok,exit,state,text,tail,ms,job?}: cmd = 1 command line, or an argv list; text = the " ++
    "output; tail = its last 30 lines; ms = the duration. A command that ended has " ++
    "state=\"exited\": ok = true when exit is 0, and a non-zero exit returns ok=false and " ++
    "does not throw (the stop rule is below). A command that still runs is NOT a pass: " ++
    "with no timeout, a command that still runs after 45 s goes on as a background job, " ++
    "and its result is ok=true, exit=-1, state=\"running\" with job=J (the stop rule does " ++
    "not fire on it). So the pass test is r.exit == 0; read r.ok as a verdict only when " ++
    "r.state is not \"running\", or pass timeout=N seconds (max 3600), which ends the " ++
    "command at N and makes no job. run{cmd=\"...\", background=true} -> the same running " ++
    "result (ok=true, exit=-1, state=\"running\", job) at once | run{job=J, " ++
    "wait?=seconds|true, kill?} -> {state,exit?,tail,text} waits for a job or ends it; the " ++
    "state of a job is \"running\"|\"ended\"|\"timeout\"|\"cancelled\", and exit is there " ++
    "after its end (ONLY builds, tests, project scripts; MUST NOT shell out: no sh " ++
    "-c/curl/git/cat/sed/rg/find/ls/ps/df/jq/sqlite3/sleep or py/node/rb/pl; use the tools " ++
    "above, http{}, and Lua)\n" ++
    LUA_LINE ++ NOTES_LINE;
pub const DIRECT_CORE_RO =
    "\n" ++
    "Core read tools (call -> result; a result is a table with .text unless its line says " ++
    "string):\n" ++
    "- read{path|paths|qid, lines?={a,b}, tail?, json?|jsonl?, symbol?|symbols?, outline?} " ++
    "-> " ++
    READ_SHAPES ++
    "- grep{pattern|patterns, path?, glob?, regex?=true, context?, body?} -> " ++
    "{rows,paths,qid,total,text} (rows: {path,line,col?,text}; regex=false for literal " ++
    "text, no |): pattern is a regex by default (\"a|b\" matches a or b); with regex=false " ++
    "it is literal text and | is a plain character; patterns={\"a\",\"b\"} matches any of " ++
    "them; path = the folder or the 1 file to search; glob=\"*.zig\" filters the file " ++
    "names; context=N adds N lines around each hit to text; body=true adds the whole " ++
    "definition around each hit. rows = 1 row per hit (line is a number, text is the " ++
    "matching line); paths = the files with a hit; total = the number of hits (no hit: " ++
    "rows={} and total=0, not an error); qid = a handle of the hit files " ++
    "(read{qid=g.qid}).\n" ++
    CORE_QUERY ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} -> {ok,exit,text,stdout,stderr}: the " ++
    "git command line as a list of strings with the subcommand first, no shell " ++
    "(git{\"log\",\"--oneline\",\"-n\",\"5\"}; git{\"diff\",\"A..B\",\"--stat\"}; " ++
    "git{\"show\",\"REV:PATH\"}); named options can follow the list in the same table: " ++
    "git{\"log\",\"--oneline\",\"-n\",\"5\", dir=\"sub/repo\", expect=\"any\"}; dir = the " ++
    "repository folder (default: the working directory); a failed git stops the script: " ++
    "expect=\"any\" returns it as {ok=false,exit,text} and the script goes on; report " ++
    "(named keys only, no list): git{} | git{staged=true, hunks=true} | git{base?, " ++
    "range?=\"A..B\", paths?={...}, log?=5} -> string: branch, status, log and diff stat " ++
    "(hunks=true adds the patches)\n" ++
    "- check{paths?={...}, expect?} -> {ok,report,items,text}: the compile and lint check " ++
    "of the project (no paths: the whole project); ok = true when clean; items = " ++
    "{{path,line,col?,severity,message}}; report and text = the printable report; a check " ++
    "result has no .exit field: read r.ok. tests{packages?, names?, expect?} -> " ++
    "{ok,passed,failed,exit,text}: the test runner of the project; names={\"...\"} selects " ++
    "tests by name, packages={\"...\"} by package; ok = true for a pass; passed and failed " ++
    "are counts; exit = the exit code of the test command (exit_code is the same number); " ++
    "the result also has skipped, timed_out and failures={{name,path?,line?,message}} " ++
    "(expect?=\"ok\"|\"any\"|\"fail\"; emit .text, not only .ok/counts, to keep " ++
    "verification banners: return { tests = t } prints t.text)\n" ++
    "- run{cmd=\"str\"|{...}, timeout?, background?, expect?=\"ok\"|\"any\"|\"fail\"} -> " ++
    "{ok,exit,state,text,tail,ms,job?}: cmd = 1 command line, or an argv list; text = the " ++
    "output; tail = its last 30 lines; ms = the duration. A command that ended has " ++
    "state=\"exited\": ok = true when exit is 0, and a non-zero exit returns ok=false and " ++
    "does not throw (the stop rule is below). A command that still runs is NOT a pass: " ++
    "with no timeout, a command that still runs after 45 s goes on as a background job, " ++
    "and its result is ok=true, exit=-1, state=\"running\" with job=J (the stop rule does " ++
    "not fire on it). So the pass test is r.exit == 0; read r.ok as a verdict only when " ++
    "r.state is not \"running\", or pass timeout=N seconds (max 3600), which ends the " ++
    "command at N and makes no job. run{cmd=\"...\", background=true} -> the same running " ++
    "result (ok=true, exit=-1, state=\"running\", job) at once | run{job=J, " ++
    "wait?=seconds|true, kill?} -> {state,exit?,tail,text} waits for a job or ends it; the " ++
    "state of a job is \"running\"|\"ended\"|\"timeout\"|\"cancelled\", and exit is there " ++
    "after its end (ONLY builds, tests, project scripts; MUST NOT shell out: no sh " ++
    "-c/curl/git/cat/sed/rg/find/ls/ps/df/jq/sqlite3/sleep or py/node/rb/pl; use the tools " ++
    "above, http{}, and Lua)\n" ++
    LUA_LINE ++ NOTES_LINE ++
    "\n" ++
    "Read-only role: edits, writes and git writes are refused, also through a shell, io or " ++
    "os; report the change that is needed.";
pub const DIRECT_JIT =
    "\n" ++
    "More: stat{path} -> {path,exists,kind?,size?,is_file,is_dir,mtime_ns?,text} (a " ++
    "missing path gives exists=false, not an error), " ++
    "procs{match?, regex?} -> {items={{pid,ppid,etime,rss_kb,job?,command}},text}, " ++
    "disk_free{path?} -> {path,free_bytes,total_bytes,text}, wait{seconds=N} -> " ++
    "str|nil,why (waits for mail for N seconds at most; default 30, max 120).\n" ++
    "Discovery: load topics 1st (skill cards): " ++
    "help{load=\"http\"}|" ++
    "help{topics=true}|help(\"topic\")|signature(\"name\")|contract(\"name\") (always-on " ++
    "cards: db, expect, data, waits, lessons). help{topics=true} lists the topic cards; " ++
    "help{load=\"<topic>\"} prints 1 card with its signatures, limits and recipes; " ++
    "help(\"topic\") searches the tools by words; signature(\"name\") gives the call form, " ++
    "every field and the result of 1 tool or helper; contract(\"name\") gives the same as " ++
    "data.";
pub const DIRECT_DELEGATE_MAIN =
    "\n" ++
    "Delegation (orchestrator > workflow > subagents). Each start call returns at once " ++
    "with the id of the new run in .run (a string); the run works on its own, and its end " ++
    "comes to you as mail. task is the whole brief of the child: write all that it must " ++
    "know.\n" ++
    "Many steps or lanes -> subagent.orchestrator{task,accept={...},query|query_skip} or " ++
    "workflow.start{name|code, args?} -> {run, text} (name = a workflow by its name, code " ++
    "= inline workflow Lua, args = the table that the workflow reads; native names: " ++
    NATIVE_WORKFLOW_NAMES ++
    "; workflow.start{name=\"lane\", args={task=\"...\"}} is code + independent review; " ++
    "help{load=\"workflow\"} gives the args of each).\n" ++
    "One slice -> subagent.code|fix|docs{task,accept={...},query|query_skip} (they change " ++
    "files; accept = the list of the checks or criteria that prove the work, e.g. " ++
    "accept={\"zig build check\"}) | subagent.investigate|design{task,query|query_skip} " ++
    "(an answer or a design; no accept) | subagent.review{of?=...,task}|eval{of=...} (of = " ++
    "the run id of the finished child to judge) -> {run, role, text} (worktree); a 2nd " ++
    "concurrent raw subagent.code from main is refused: use workflow.start or " ++
    "subagent.orchestrator.\n" ++
    "Scout first: run query{}/grep{} first and pass query={{clone=r.qid}} (list of " ++
    "{clone=qid}; single {clone=r.qid} also works) so children skip re-discovery; with no " ++
    "result to pass, give query_skip=\"why\" (a short reason). Optional on each start: " ++
    "name?, model?, effort?=\"low\"|\"medium\"|\"high\"|\"xhigh\".\n" ++
    "Do not duplicate child work; review delegated code diffs before merging " ++
    "(subagent.review{of=<run_id>}; a lane workflow reviews its own diff). Deterministic " ++
    "continuation/rework: subagent.handoff{id=\"<run>\"} -> {text}, the handoff that the " ++
    "run filed.\n" ++
    "Checklist (survives folds): " ++
    "plan{action?=\"create\"|\"step\"|\"entry\"|\"decide\"|\"show\"|\"list\"|\"drop\"|\"con" ++
    "tinuation\", title?, summary?, steps?, step?, state?, brief?, accept?, checks?, " ++
    "notes?, plan?} -> {plan?, id?, text}: the live plan of 1 multi-step delivery (at most " ++
    "8 steps), kept in planner.db and shown to you again after each fold. text = the " ++
    "receipt. With no action, the fields select it: title or steps make a plan, and step " ++
    "updates a step. plan=N (id=N is the same key) names another plan than the open one.\n" ++
    "  create: local pl = plan{title=\"...\", summary?=\"...\", steps={...}} -> {plan, id, " ++
    "text}: pl.id and pl.plan are both the number of the new plan; the steps get the " ++
    "numbers 1..n, and step 1 is active. A step is a string, or {title=\"...\" (required), " ++
    "summary?=\"...\", accept?={\"criterion\", ...} (a list), needs?={1}, uses?={1}, " ++
    "who?=\"...\"}: needs and uses are lists of step numbers; never the keys " ++
    "description/acceptance/check/verify.\n" ++
    "  update a step: plan{step=N, " ++
    "state?=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\", brief?=\"...\", " ++
    "accept?={...}, notes?=\"...\", checks?={{n=1, pass=true, note?=\"...\"}}}: brief is " ++
    "the new text of the step (an update takes brief, never summary or title); accept is " ++
    "the list of its criteria; checks gives the verdict of criterion n.\n" ++
    "  add a step: plan{action=\"step\", title=\"...\", summary?=\"...\"} appends a todo " ++
    "step; never give title together with state, brief, notes or checks.\n" ++
    "  read: plan{action=\"show\"} prints the outline of the open plan (with step=N: the " ++
    "detail of 1 step) | plan{action=\"list\"} prints the plans.\n" ++
    "  record: plan{action=\"entry\", step=N, kind=\"task\"|\"report\"|\"review\"|\"fix\", " ++
    "text=\"...\", verdict?=\"approve\"|\"changes\"} (kind=\"review\" needs verdict) | " ++
    "plan{action=\"decide\", what=\"...\", why=\"...\", evidence=\"a sha, file:line, doc " ++
    "or URL\", result?=\"...\"}.\n" ++
    "  end: plan{action=\"drop\"} ends a plan that you cannot finish. " ++
    "action=\"continuation\" is only for an explicit user request.\n" ++
    "Ask user: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}, " ++
    "kind?=\"choice\"|\"confirm\"|\"number\"|\"rank\"|\"text\"}}} -> string, the answer.\n" ++
    "Messages: msg{to, text} -> {resumed?,text} sends text to the run with the id to; an " ++
    "ended child of yours starts again with that text (resumed = its id).\n" ++
    wait_forms("workflow.start");
pub const DIRECT_MAIN_RESTRICTED =
    "\n" ++
    "Coordination: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}, " ++
    "kind?=\"choice\"|\"confirm\"|\"number\"|\"rank\"|\"text\"}}} -> string, the answer; " ++
    "local m, why = wait{mail=true, seconds?=30} -> 2 values, never a table: m = the mail " ++
    "text, or m = nil and why = the reason (it waits for seconds at most, max 120).";

pub const DIRECT_DELEGATE_ORCHESTRATOR =
    "\n" ++
    "Delegation: each start call returns at once with the id of the new run in .run (a " ++
    "string); the run works on its own, and its end comes to you as mail. task is the " ++
    "whole brief of the child: write all that it must know. Run children via " ++
    "workflow.run{name|code, args?} -> {run, text} (name = a workflow by its name, code = " ++
    "inline workflow Lua, args = the table that the workflow reads) using " ++
    "subagent.code|fix|docs{task,accept={...},query|query_skip} (they change files; accept " ++
    "= the list of the checks or criteria that prove the work) or " ++
    "subagent.investigate|design{task,query|query_skip} (an answer or a design; no accept) " ++
    "(query={{clone=r.qid}} list or {clone=r.qid}, or query_skip=\"why\" with no result to " ++
    "pass; reviews go to subagent.review{of?=...,task}, of = the run id of the finished " ++
    "child to judge) -> {run, role, text}.\n" ++
    "Messages: msg{to?=parent, text} -> {resumed?,text} sends text to your parent, or to " ++
    "the run with the id to; an ended child of yours starts again with that text (resumed " ++
    "= its id).\n" ++
    wait_forms("workflow.run") ++
    "\n" ++
    done_guidance(.orchestrator);

pub const DIRECT_SUBAGENT =
    "\n" ++
    "Coordination: msg{to?=parent, text} -> {resumed?,text} sends text to your parent run " ++
    "(to=\"<run id>\" sends it to that run). local m, why = wait{mail=true, seconds?=30} " ++
    "-> 2 values, never a table: m = the mail text, or m = nil and why = the reason (it " ++
    "waits for seconds at most, max 120).";

pub const DIRECT_SUBAGENT_REPORT = DIRECT_SUBAGENT ++ "\n" ++ done_guidance(.generic);
pub const DIRECT_ORACLE = DIRECT_SUBAGENT;
