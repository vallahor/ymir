//! Static codemode tool description prose, examples, and help/workflow guides.
//! Pure data. Bundled Tier-3 `.zon` workflow names come from `workflow/bundled.zig`.

const std = @import("std");
const run_module = @import("../subagent/run.zig");
const bundled_workflows = @import("../workflow/bundled.zig");
pub const TaskKind = run_module.TaskKind;

/// Closed profile selecting tailored `done{}` examples for agents that finish with `done{}`.
/// Never shown to `main`, `oracle`, or non-reporting subagents.
pub const DoneProfile = union(enum) {
    generic,
    orchestrator,
    task: TaskKind,
};

/// Shared `done{}` header & compact check rule across reporting profiles
/// (full rules: signature("done")).
const DONE_HDR = "(flat top-level fields, never result={...}; " ++
    "host auto-fills git/not_checked, and checks only from check/tests/steps, NOT run): ";
const DONE_RULES =
    "pass after file changes needs >=1 exit-0 check & 0 failed checks " ++
    "(when verified via run, pass explicit checks={{cmd=\"...\", exit=0}}; else " ++
    "status=\"issues\"); full fields/examples: signature(\"done\").";
/// Concise copy-ready `done{}` examples for agents that must finish with `done{}`.
pub fn done_guidance(profile: DoneProfile) []const u8 {
    return switch (profile) {
        .generic => "End with done{} " ++ DONE_HDR ++
            "done{status=\"pass\", summary=\"what changed and verified\"} | " ++
            "status=\"issues\"|\"blocked\". " ++ DONE_RULES,
        .orchestrator => "End after children finish with done{} " ++ DONE_HDR ++
            "done{status=\"pass\", summary=\"slices merged, verdicts, checks\"} | " ++
            "status=\"issues\"|\"blocked\". " ++ DONE_RULES,
        .task => |kind| switch (kind) {
            .code, .integrate, .docs => "End with done{} " ++ DONE_HDR ++
                "done{status=\"pass\", summary=\"implemented X; verified Y\"} | " ++
                "status=\"issues\"|\"blocked\". " ++ DONE_RULES,
            .fix => "End with done{} " ++ DONE_HDR ++
                "done{status=\"pass\", summary=\"fixed X\", cause=\"root cause\", " ++
                "red_green={\"<test name>\"}} (tests{names={...}} red before fix & green after, " ++
                "or red_green_verify=true). " ++ DONE_RULES,
            .review => "End review with done{} (never plain text; flat top-level fields, " ++
                "never result={...}; host auto-fills check/tests/steps, NOT run): " ++
                "done{status=\"pass\", verdict=\"approve\", summary=\"...\", " ++
                "notes={{text=\"...\", owner=\"reviewer\"}}} | verdict=\"changes\", " ++
                "blockers={{path=\"src/a.zig\", line=12, why=\"...\"}}. " ++
                DONE_RULES,
            .investigate => "End with done{} " ++ DONE_HDR ++
                "done{status=\"pass\", summary=\"...\", answer=\"full answer\", " ++
                "findings={{path=\"src/a.zig\", line=12, claim=\"...\", evidence=\"...\"}}}. " ++
                DONE_RULES,
            .design => "End with done{} " ++ DONE_HDR ++
                "done{status=\"pass\", summary=\"...\", doc_path=\"docs/x.md\", " ++
                "slices={{title=\"slice 1\", accept=\"...\", files={\"src/a.zig\"}}}}. " ++
                DONE_RULES,
            .eval => "End eval with done{} (never plain text; flat top-level fields, " ++
                "never result={...}; host auto-fills check/tests/steps, NOT run): " ++
                "done{status=\"pass\", verdict=\"pass\"|\"fail\", summary=\"...\", " ++
                "criteria={{text=\"...\", " ++
                "verdict=\"pass\", evidence={cmd=\"...\"}}}} (add " ++
                "rework={{criterion=\"1\", hint=\"...\"}} on fail); " ++
                "full fields/examples: signature(\"done\").",
            .summarize => "End summary with done{} (flat top-level fields, " ++
                "never result={...}): done{status=\"pass\", summary=\"...\", doing=\"...\", " ++
                "done_since={{item=\"...\", evidence=\"<id>\"}}, next={}, cursor=\"<c>\"}; " ++
                "full fields/examples: signature(\"done\").",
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
    "written; edits={...} applies disjoint pre-call ranges in any order against the same " ++
    "snapshot (no sorting needed)). write{}, formatters (e.g. zig fmt), and any run{} command " ++
    "that modifies a " ++
    "file invalidate prior read{} snapshots: re-read target lines (read{path, lines={a,b}}) " ++
    "before edit{}, or pass seen=true|\"lint\" (e.g. edit{path=p, lines={a,b}, replace=..., " ++
    "seen=true}, top-level or per item) when lines come from fresh check/compiler/lint/diff " ++
    "output (applies to current disk lines without remapping). After an edit or check without " ++
    "re-reading, only lines before earlier edits keep their original numbers; re-read " ++
    "changed/later lines or pass seen=\"check\"|true with current lines. Multi-file: " ++
    "edit{glob|paths|qid, find, with, regex?, kinds?, steps?, expect?}; " ++
    "write{path, content|append}. Never guess unread lines.\n";
const QUERY_LINE =
    "  Query: files{}, symbols{}, db{} share QueryOpts (where?, select?, group?, agg?, order?, " ++
    "limit?, offset?, schema?, continue?, full?) -> {rows,count,more,qid,text}. Filter ops: " ++
    "where={col=val|{ne|contains|not_contains|icontains|like|not_like|prefix|not_prefix|" ++
    "suffix|not_suffix|gt|gte|lt|lte|one_of|[\"in\"]|not_in|between|null|[\"not\"]=...}} " ++
    "(files: kind=\"dir\" lists folders; depth=1 lists direct entries; " ++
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
    "s:trim(); string.replace(s, old, new) -> text, count; re.* takes regex (RE2-like + " ++
    "lookaround, no backrefs); string.* takes Lua patterns; text_result works with ..\n" ++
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

/// The names of the bundled Tier-3 `.zon` workflows, comma-separated.
pub const BUNDLED_WORKFLOW_NAMES = names: {
    var text: []const u8 = "";
    for (bundled_workflows.ENTRIES, 0..) |entry, index| {
        text = text ++ (if (index > 0) ", " else "") ++ entry.name;
    }
    break :names text;
};
pub const NATIVE_WORKFLOW_NAMES = BUNDLED_WORKFLOW_NAMES;

/// Common `args` keys accepted by bundled `.zon` workflows.
pub const NATIVE_ARGS_COMMON =
    "task:string, query?:table, query_skip?:string, slices?:string[], issues?:string[]";

/// One summary line for each bundled `.zon` workflow: "\n  NAME: summary".
pub const NATIVE_WORKFLOW_ARGS =
    "\n  design: architecture design exploration + human approval gate." ++
    "\n  docs: documentation author stage in an isolated worktree." ++
    "\n  fanout: loop slices through nested lane workflows + final review." ++
    "\n  investigate: read-only root-cause investigation." ++
    "\n  issue_factory: bounded loop processing args.issues via nested lane workflows." ++
    "\n  lane: isolated code -> check -> independent review + bounded rework." ++
    "\n  review: single read-only independent code review." ++
    "\n  review_panel: parallel 3-lens review (policy, tests, behavior)." ++
    "\n  solo: single code agent -> check + bounded rework." ++
    "\n  tdd: red-green-refactor loop (failing test -> fix -> check -> review).";

/// The multi-agent hierarchy, for the workflow and subagent help topics.
pub const HIERARCHY =
    "Workflow model (3-tier declarative .zon + deterministic Lua runtime):\n" ++
    "  - Discovery: workflow.catalog{} lists available .zon/.lua workflows across " ++
    ".ymir/workflows/ > ~/.ymir/workflows/ > bundled defaults.\n" ++
    "  - Execution: workflow.start{name|path|code, args?} (main, async; end comes as mail) " ++
    "or workflow.run{name|path|code, args?, inline?} (durable journaled replay).\n" ++
    "  - Management: workflow.wait{ids}, .status{id?}, .cancel{id}, .handoff{id}, .list{}, " ++
    ".cleanup{}, .resume{ref}, .patch{run, code}.\n" ++
    "  - Agents inside workflows report completion via done{}.\n";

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
        "local r = run{cmd={\"zig\",\"build\",\"check\"}, timeout=120, expect=\"any\"}; return {exit=r.exit, tail=r.tail}",
    },
    .{ "stat", "local s = stat{path=\"src/main.zig\"}; text(s.text)" },
    .{ "disk_free", "local d = disk_free{}; text(d.text)" },
    .{ "git", "text(git{paths={\"src/main.zig\"}, hunks=true})" },
    .{ "check", "local r = check{paths={\"src/main.zig\"}}; text(r)" },
    .{ "tests", "local r = tests{packages={\"src/pkg\"}}; return {ok=r.ok, passed=r.passed, failures=r.failures}" },
    .{ "steps", "text(steps{{name=\"check\", command=\"zig build check\"}})" },
    .{ "http", "local r = http{url=\"https://api.example.com/status\"}; text(r.text)" },
    .{ "help", "text(help(\"git\"))" },
    .{ "continue", "continue{run=\"r1\"}" },
    .{ "resume", "resume{run=\"r1\", edit=1, lines={10, 12}, replace=\"new line\"}" },
    .{ "pick", "text(pick(r, {\"path\", \"line\"}))" },
    .{ "wait_for", "text(wait_for{path=\"run.log\", match=\"EXIT\", seconds=120})" },
    .{ "procs", "return db{from=\"procs\"}" },
    .{
        "lines",
        "return read{path=\"run.log\"}.lines:flat_map(function(l, i) if l:contains(\"ERR\") then return i .. \":\" .. l end end)",
    },
    .{ "re", "local m = re.match(line, [=[fn (\\w+)]=]); if m then print(m) end" },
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
        "workflow",
        "local c = workflow.catalog{}; local w = workflow.start{name=\"lane\", " ++
            "args={task=\"fix src/foo.zig\"}}; return {catalog=c, run=w}",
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
    "script with local w = workflow.run{...}; text(workflow.wait{ids={w.run}}); main uses " ++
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
    "- read{path, lines?={a,b}|{{a,b},{c,d}}, tail?, json?|jsonl?} -> table (each mode has .text):\n" ++
    "  path=\"a\" -> {path,content,text,lines,total,first,last}: content=raw string, lines=line list; " ++
    "text=N#tag refs. Whole-file read <=800L/48KiB (never split <=800L; for larger files use " ++
    "lines={a,b} 1-based inclusive, lines={{a,b},{c,d}} -> {entries={{first,last,content,lines,text}},text,total} with NO top-level .lines, or tail=N max 2000).\n" ++
    "  path={\"a\",\"b\"} (or r:read(opts?)) -> {items={{path,content,text,total,first,last}},paths,text} " ++
    "(<=400L/file; accepts lines={a,b}/tail=N).\n" ++
    "  json=true -> {path,data,json,text}; jsonl=true -> {rows,items,text} (1 obj/line, no 800L cap).\n";
/// The grep{} line of both cores.
const GREP_LINE =
    "- grep{pattern, path?, glob?, regex?=true, extract?, multiline?, kinds?={\"code\"|\"comment\"|" ++
    "\"string\"}, context?, body?, where?, select?, group?, agg?, order?, limit?} -> " ++
    "{rows,count,total,totals,more,qid,paths,text} (rows: {path,line,col?,text,match,cap1?," ++
    "captures?,end_line?,<named>?}): text/regex/strings/comments/logs (for code defs/refs/callers/" ++
    "imports/calls use symbols{}). pattern=\"re\"|{\"a\",\"b\"} (RE2+lookaround+(?<k>...), never Lua %w; " ++
    "regex=false literal); extract=true (all matches/line); multiline=true (auto on (?s)/\\n); " ++
    "body=true returns full enclosing def/fn bodies with N#tag for direct edits (prefer over context=N + read{} on >800L files); " ++
    "r.totals={rows,files} always present (pre-group when grouped; group/agg scans 50k hits). limit<=2000; 0 hits -> rows={}, total=0.\n";
const RUN_LINE =
    "- run{cmd=\"str\"|{...}, cwd?, timeout?, background?, expect?=\"ok\"|\"any\"|\"fail\"} -> " ++
    "{ok,exit,state,text,tail,ms,job?} (no .stdout -- use .text/.tail; tail = last 30 lines): " ++
    "ok iff exit == 0 (no throw); prefer timeout=N (<=3600s) over background=true " ++
    "(>45s bg jobs & run{job=J, wait?=seconds|true, kill?}: help{load=\"waits\"}).\n";
/// Core-tool signature lines injected dynamically when the project has checkers / test runners.
pub const CHECK_TOOL_LINE =
    "- check{paths?} -> {ok,report,text,items}: fast compiler/type/lint diagnostics (no tests, " ++
    "no throw); prefer over run{} while editing; omit paths to check uncommitted changes.\n";
pub const TESTS_TOOL_LINE =
    "- tests{packages?, names?, seconds?} -> {ok,passed,failed,skipped,failures,text,exit} " ++
    "(passed_names? when runner lists names): structured test runner (no throw; ok=true on " ++
    "packages means every test in those packages ran -- do not re-run with names= after a " ++
    "passing package run; names fails closed on 0 match).\n";
pub const VERIFY_RECIPE_BOTH =
    "- Edit + verify + test in 1 call (prefer over run{}): batch ALL source + test edits (append " ++
    "focused tests to existing *_test.* files), then `local c = check{paths={...}}; if not c.ok " ++
    "then return {check=c} end; local t = tests{packages={...}}; return {check_ok=true, " ++
    "tests={ok=t.ok, passed=t.passed, failed=t.failed, failures=t.failures}}` (if t.ok, stop and " ++
    "answer in <=5 terse bullets; never re-run with names=)\n";
pub const VERIFY_RECIPE_CHECK =
    "- Verify (prefer over run{}): check{paths={p}} (or e:check()) in the same script after editing " ++
    "(omit paths for all uncommitted changes)\n";
pub const VERIFY_RECIPE_TESTS =
    "- Verify (prefer over run{}): 1 tests{packages=...} call in the same script as the final edit " ++
    "(if ok=true, all tests in those packages ran -- stop and answer concisely; never re-run with names=)\n";
/// Lua & pattern notes of both cores (full regex syntax lives in help{load="regex"}).
const LUA_LINE =
    "Lua: fields marked ? or absent row cols (dir has no lines) can be nil -> (r.exit or \"-\"). " ++
    "Result text/rows/items/lines are never nil (no `or \"\"`/`or {}`). " ++
    "skill{load=\"name\"} -> string. Built-ins: s:trim(), s:replace(old, new) (literal), " ++
    "s:starts_with(p), s:ends_with(p), s:contains(p), json.encode(v)->str, json.decode(s)->val " ++
    "(wrap in try(json.decode(s)):or_else(fb)), json.array{}.\n" ++
    "Patterns: grep{}, filter({match=...}), and re.* use RE2+lookaround+(?s)/(?<k>...) in [=tag[...]=tag] " ++
    "(NEVER Lua %w in RE2): re.match(s,pat,init?,flags?) -> match|cap1,cap2... (captures directly); " ++
    "re.find(s,pat,init?,flags?) -> start,end,caps... (byte positions FIRST, not captures!); " ++
    "re.find_all(s,pat,flags?) -> str/cap1 or caps[] if >=2 groups, 0 hits->{}; " ++
    "re.gsub(s,pat,repl,n?,flags?) (repl: %0-%9 str, table, or fn). " ++
    "string.* and count(s,pat) use Lua % patterns (literal: s:find(x,1,true), count(s,lit,true)). " ++
    "Full regex: help{load=\"regex\"}.";
/// Unified code query contract; DB/SQLite/session/scope details live behind help{db=...}.
const CORE_QUERY =
    "Shared Scope (files, symbols, grep, edit, read): path?=\".\"|\"file\"|{\"a\",\"b\"}, " ++
    "glob?=\"*.zig,!*_test.zig\" (comma-separated, ! excludes).\n" ++
    "Shared QueryOpts (files, symbols, db; grep supports where/select/group/agg/order/limit):\n" ++
    "  where={col=v | col={op=v}} (ne|gt|lt|ge|le|like|not_like|contains|not_contains|icontains|" ++
    "prefix|not_prefix|suffix|not_suffix|not_in|null=true/false|between={a,b}|[\"in\"]|one_of; " ++
    "prefix/suffix/contains accept str or list e.g. not_prefix={\"a/\",\"b/\"}); " ++
    "select={\"col\",...} (REPLACES defaults); group=\"col\"|{\"c1\",\"c2\"}; " ++
    "agg={calls=\"count\",files=\"count_distinct(path)\"}; order=\"col\"|\"-col\"; " ++
    "limit=N (<=1024; grep<=2000); offset=N; schema=true; full=true.\n" ++
    "  Prefer server group/agg or lazy :agg() on >1024-row repos: files/symbols/grep ALWAYS " ++
    "include r.totals={rows,files,groups?} across all post-where matches (pre-group/limit; groups=distinct groups). agg without group returns 1 summary row.\n" ++
    "Result Pipes (chain on any query/search/edit result; 0-hit is safe no-op; spans ALL matched files):\n" ++
    "  r:next() -> next page | r:all(max_pages?=32) -> full rows (also drains grep{}; omits limit -> up to 4096 rows in Lua while .text stays compact)\n" ++
    "  r:read(opts?) -> read matched files (lines/tail) | r:edit(opts) -> bulk edit ONLY matched files\n" ++
    "  r:rename(new_name, opts?) -> AST-safe code rename on symbols{kind=\"refs\"} (opts: {dry?,max_files?,expect?}; returns edit receipt)\n" ++
    "  e:check() -> checks e.changed_paths (no-op if 0 written or dry)\n" ++
    "- files{path?, glob?, depth?, ...QueryOpts} -> {rows,count,total,totals,more,qid,text}: " ++
    "rows:{path,mtime,lang?,lines?,bytes?,ext?,kind?,depth?} (default files only; depth= adds dirs).\n" ++
    "- symbols{kind?=\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", path?, name?, match?, " ++
    "body?, context?, glob?, lang?, ...QueryOpts} -> {rows,count,total,totals,more,qid,text}: " ++
    "DEFAULT for ALL code queries (AST+fallback; skips comments/strings). name=\"fn\"|{\"fn\",\"Type\"}; " ++
    "match=\"a|b\"; body=true adds N#tag .text AND raw d.body; context=N (0..10 N#tag lines). " ++
    "Return directly for N#tag edits.\n" ++
    "  defs:{path,line,end_line,lines,name,kind,enclosing} (top-level enclosing=\"\"; omit name/match for outline; " ++
    "where={kind=\"fn\"}->function+method) | calls:{path,line,callee,receiver,leaf,resolved_callee,in_test,enclosing,text} " ++
    "(e.g. titan.ui.label->receiver=\"titan.ui\",leaf=\"label\"; resolved_callee expands local aliases & works in where/group/:filter) | " ++
    "callers:{path,line,enclosing,callee,in_test,snippet} | refs:{path,line,name,enclosing,kind,text} | " ++
    "imports:{path,line,target,alias,kind,resolved_path,module}.\n" ++
    "- db{target?=\"session\"|\"project\"|\"planner\"|\"ymir\"|path, from?, sql?, args?, of?, ...QueryOpts} -> " ++
    "{rows,count,more,qid?,columns?,text}: from= (sessions, runs, reports, handoffs, plans, backlog, " ++
    "lessons, commits, procs) takes NO target=; call help{db=...} or db{target=...,schema=true} / " ++
    "db{from=...,schema=true} BEFORE unknown tables/cols.\n";
/// The 3 waits and run management calls for roles that delegate.
fn wait_forms(comptime starter: []const u8) []const u8 {
    return "Waits (never poll; wait only when idle; full fields: help{load=\"waits\"}): " ++
        "wait{mail=true, seconds?=30} | workflow.wait{ids={...}} (" ++
        starter ++ " .run IDs) | wait_for{job=J}.\n" ++
        "Manage: workflow.status/cancel/handoff/list/cleanup{ids?|filters?, dry?}/" ++
        "resume/patch (full API: help{load=\"workflow\"}).";
}

/// Crisp mental-model header: VM extensions, Parallelism, Output, Errors, and Closed-World rules.
pub const DIRECT_INTRO =
    "Lua 5.4 over bare Ymir globals (no require, no os.execute/io.popen). VM " ++
    "extensions: (a) `:` calls data helpers as methods on any list, string, tool result, or nil " ++
    "local/field/call (use :, not .map; parenthesize literals: ({\"a\",\"b\"}):map(f); nil " ++
    "data & pure string methods return safe empties with a footer note & write-taint guard, " ++
    "while undefined globals still throw; :or_else(fb) works on any value including " ++
    "nil/primitives). " ++
    "(b) try(expr). (c) `..` joins strings, numbers, and booleans (\"ok=\" .. r.ok; never " ++
    "++/+, never tostring(); nil fails). (d) Raw strings: [=tag[...]=tag] (prefer named tags " ++
    "absent from body like [=e[...]=e] over [==[; close with BOTH ] brackets; no \\ escapes, " ++
    "1st \\n dropped; never [[...]] around ]]).\n" ++
    "Style & Order: terse 1-stmt/line Lua (short locals r/g/s, no comments); fresh Lua VM per " ++
    "call (persist cross-turn data with store(k,v)/load(k) or pass literal qid strings). Consecutive read{}, " ++
    "grep{}, files{}, and symbols{} calls run in parallel -- put reads/searches first; effects " ++
    "run in order. End with `return { k = v, ... }` (nil omitted). text()/print() emit " ++
    "side-channel and return nil (join .. r.text, never .. text(r)). Minimize turns & thinking: " ++
    "batch all named files + target symbols + test list in turn 1, then apply all edits + check/tests in 1 call; keep final answer concise (<=6 lines).\n" ++
    "Errors & Stop rule: throws (missing file, refused edit, bad arg) stop at once (writes " ++
    "stay; resume{run=\"rN\", ...}). Wrap throwing calls with try(expr) (1 expr, never " ++
    "try(f, x)): ok -> value (adds ok=true if table); err -> {ok=false, text, error, " ++
    "rows={}, items={}, lines={}}; test r.ok == false (never `not r.ok`; only plain lists " ++
    "have ok == nil; .ok on str/num throws -- for expr returning a primitive like json.decode, " ++
    "use try(expr):or_else(fb) or type(r)==\"table\" and r.ok==false). Failed run defaults to " ++
    "expect=\"ok\" (returns ok=false and stops before next effect unless you read " ++
    "r.ok/r.exit/r.tail). Pass expect=\"any\" on run/git to continue with fields intact " ++
    "(never try() run/git; " ++
    "expect=\"fail\"/dry: help{load=\"expect\"}). retry{attempts=N, fn=fn, delay_ms?=0} " ++
    "retries throws/ok==false (1..10). pcall(f, x) -> ok, val catches refusals.\n" ++
    "Closed world: only listed args, finite a|b|c enums, and discovered paths/cols/tables " ++
    "exist (else throws). Sig: a? optional, a?=v default, a|b pick 1, {{...}} list, ->{a,b?}.";

/// Data helper contracts with first-class `:` chaining and copy-ready pipelines.
const DIRECT_SHAPE =
    "- Data helpers (REQUIRED -- NEVER write for/ipairs/pairs/gmatch loops or out[#out+1]=...; " ++
    "full card: help{load=\"data\"}). Always chain `:` methods (auto-unwraps .rows/.items/.lines/" ++
    ".entries/strings; `:method()` never collides with non-function fields like `.count`). " ++
    "k_or_fn = \"field\" | \"a.b\" | fn(x, i).\n" ++
    "  Lazy pushdown & shared scan: files{}/symbols{} are lazy & statically schema-checked -- chaining :filter/:reject/:sort_by/:take/:drop/:pick/:map/:agg/:top/:count/:sum/:first/:any/:none/:min_by/:max_by pushes down natively and shares 1 disk/AST scan across queries in `return {...}` (where=/agg= params also work).\n" ++
    "  :filter(pred) | :reject(pred) (pred: {k=v} | {k={op=v}} | bare {op=v} on strings | fn(x,i); ops: ne,gt,ge,lt,le,between,null,in/one_of,not_in,contains,icontains,prefix,suffix,match; str ops take str|list) | :map(k_or_fn) (skips nil)\n" ++
    "  :flat_map(k_or_fn?) (splices arrays; keeps non-empty dicts/scalars; skips nil/{}/try-fail) | :compact() (drops nil/\"\"/try-fail)\n" ++
    "  :each(fn) (side-effects fn(x,i), returns self) | :reduce(init, fn) (fn(acc,x,i)->next_acc) | :pipe(fn, ...) (inline fn(xs,...))\n" ++
    "  :partition(pred?) -> {ok,err} (no pred: ok==false -> err) | :or_else(fb|fn) | :pick({\"a\",\"b\"}) (strict)\n" ++
    "  :sort_by(k_or_fn?, \"-col\"|\"asc\"|\"desc\"?) (leading \"-\" always desc) | :first(pred?) | :last(pred?) | :min_by(k) | :max_by(k)\n" ++
    "  :take(n|-n, start?) | :drop(n|-n) | :reverse() | :chunk(n) | :zip(ys) | :any(pred?) | :every(pred) | :none(pred?)\n" ++
    "  :slice(first, last) -> 1-based inclusive lines joined by \"\\n\" (read{}, line lists, strings; respects r.first; clamps, disjoint -> \"\")\n" ++
    "  :count(pred?) (pushed down on lazy files/symbols; page rows on materialized result, repo total is r.totals.rows/r.total) | :uniq(k?) | :sum(k_or_fn?) (empty -> 0)\n" ++
    "  :top(n?) | :top(k_or_fn, n?=15) -> {{key,count}} desc (alias :count_by) | :contains(v) (list: exact elem; str: substr)\n" ++
    "  :agg(group?, {col=\"count\"|\"count_if(f|f=='v'|f!='v'|f:starts_with('p')|f:ends_with('s')|f:contains('x'))\"|\"count_distinct(f)\"|\"sum(f)\"|\"avg(f)\"|\"min(f)\"|\"max(f)\"|\"first(f)\"}, order?) -> list (group: \"col\"|{\"c1\",\"c2\"}|fn; ungrouped `:agg(spec)` -> 1-row list; optional order=\"-col\")\n" ++
    "  :join_by(ys, lk, rk?) | :left_join(ys, lk, rk?) | :semi_join(ys, lk?, rk?) | :anti_join(ys, lk?, rk?) (O(N+M) hash joins; semi/anti also take scalar lists)\n" ++
    "  :group_by(k) | :index_by(k, val_k_or_fn?) | :stats(k?) | :entries() -> {{key,value}} | keys(t) | values(t) | :split(sep?) | :join(sep?)\n" ++
    "  union(a, b, ...) -> flat spliced list (auto-unwraps results, skips nil/{}/try-fail)\n" ++
    "  Strings: :filter/:map/:flat_map/:take/:slice/:split/:count/:trim/:replace/:starts_with/:ends_with/:contains (plus :reject/:drop/:first/:last/:any/:every/:none).\n";
const RECIPE_READS =
    "- Turn 1 discovery (1 parallel call): return { a = read{path=\"named_file\"}, " ++
    "hits = grep{pattern=\"handler|event\", path=\"src/pkg\", body=true}, " ++
    "refs = grep{pattern=\"field_or_sym\", path=\"src/pkg\"}, " ++
    "tests = files{path={\"src/pkg1\",\"src/pkg2\"}, glob=\"*_test.*\", select={\"path\",\"lines\"}} } " ++
    "-- read <=800L files whole; on >800L files use grep{body=true}/symbols{body=true} instead of dumping whole files.\n";
const RECIPE_SYMBOLS =
    "- AST jump & callers: (ALWAYS start with symbols{}, not grep{}; return directly for N#tag edits) " ++
    "return { defs = symbols{path=\"src\", name={\"fn_a\",\"TypeA\"}, body=true}, " ++
    "callers = symbols{kind=\"callers\", name=\"fn_a\", path=\"src\", context=2} } | " ++
    "fuzzy: symbols{path=\"src\", match=\"retry|backoff\", body=true}\n";
const RECIPE_QUERY =
    "- Query & aggregate: return { big = files{path=\"src\", glob=\"*.zig\", where={lines={gt=300}}, " ++
    "select={\"path\",\"lines\"}, order=\"-lines\", limit=10}, " ++
    "top = symbols{kind=\"calls\", path=\"ui\", glob=\"*.zig,!*_test.zig\", group=\"callee\", " ++
    "agg={calls=\"count\", files=\"count_distinct(path)\"}, order=\"-calls\", limit=20} } -- grouped r.totals has {rows,files}.\n";
const RECIPE_EXTRACT =
    "- Extract per-def (no char loops): return symbols{path=p, where={kind=\"const\", enclosing=\"\"}, body=true}" ++
    ":map(function(d) local v = re.find_all(d.body, [=[\"(?:\\\\.|[^\"\\\\])*\"]=]); " ++
    "return { name=d.name, line=d.line, end_line=d.end_line, vals=v } end)\n";
/// The shell argv recipe of both recipe lists. Prefix `\n- Run argv & expect:` matches SHELL_CUTS.
const RECIPE_RUNS =
    "- Run argv & expect: run{cmd={\"zig\",\"fmt\",table.unpack(paths)}} | local r = " ++
    "run{cmd={\"zig\",\"build\",\"check\"}, expect=\"any\"}; if r.ok == false then return " ++
    "{ exit=r.exit, tail=r.tail } end (batch runs: help{load=\"data\"})\n";
/// The try(expr) recipes of both recipe lists.
const RECIPE_TRY =
    "- Parallel try & fallback: return { a = try(read{path=\"a\"}), cfg = " ++
    "try(read{path=\"cfg.json\", json=true}):or_else({data={}}) }\n" ++
    "- Fan-out skip/keep fail: return paths:flat_map(function(p) return try(grep{pattern=\"TODO\", " ++
    "path=p}) end):top(\"path\", 15)\n";

/// The recipes of a role that edits.
pub const DIRECT_PATTERNS_EDIT =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    RECIPE_SYMBOLS ++
    RECIPE_QUERY ++
    RECIPE_EXTRACT ++
    "- Edit/insert (fresh lines/\"N#tag\" from read{} or symbols{body=true|callers|refs} -- edit " ++
    "directly without re-reading; insert via line+before|after, never replace): " ++
    "edit{path=p1, edits={{line=\"a#tag\", replace=[=e[...]=e]}, {lines={\"b#tag\",\"c#tag\"}, replace=[=e[...]=e]}, {line=\"d#tag\", " ++
    "after=[=e[...]=e]}}}; edit{path=p2, line=e, before=[=e[...]=e]}\n" ++
    "- Safe AST rename + check: local e = symbols{kind=\"refs\", name=\"old_fn\", path=\"src\", " ++
    "glob=\"*.zig,!*_test.zig\"}:rename(\"new_fn\", {max_files=30}); return { files=e.files_changed, edits=e.edits_applied, check=e:check() }\n" ++
    "- Scoped migration: local e = grep{pattern=[=[\\bold_api\\b]=], path=\"ui\", glob=\"*.zig,!*_test.zig\", " ++
    "kinds={\"code\"}}:edit{steps={{find=[=[\\bold_api\\b]=], with=\"new_api\", regex=true, kinds={\"code\"}}, " ++
    "{insert=[=[const api = @import(\"api.zig\");]=], after=[=[const std = @import(\"std\");]=], unless=\"api.zig\"}}, " ++
    "max_files=30}; return { files=e.files_changed, edits=e.edits_applied, check=e:check() }\n" ++
    RECIPE_RUNS ++
    RECIPE_TRY ++
    DIRECT_SHAPE;

/// The recipes of a read-only role.
pub const DIRECT_PATTERNS_RO =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    RECIPE_SYMBOLS ++
    RECIPE_QUERY ++
    RECIPE_EXTRACT ++
    "- Batch diff: return { hits = grep{pattern=\"sym\", path=\"src\"}, " ++
    "diff = git{staged=true, hunks=true} }\n" ++
    RECIPE_RUNS ++
    RECIPE_TRY ++
    DIRECT_SHAPE;
pub const DIRECT_CORE_EDIT =
    "\n" ++
    "Core tools (-> table with .text unless noted string):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- edit: positional OR bulk (never mix) -> {ok,text,files_changed,edits_applied,changed_paths,by_file?,written} " ++
    "(refusal throws & writes nothing).\n" ++
    "  positional: edit{path, lines={a,b}|{\"a#tag\",\"b#tag\"}|line=N|\"N#tag\", replace|before|after, " ++
    "edits?, seen?, force?, dry?} (replace=\"\" deletes; \"\\n\" blank line; edits={{...}} batches disjoint ops; " ++
    "seen=true uses plain int lines).\n" ++
    "  bulk: edit{path|glob|qid, find, with, regex?=false, kinds?, max_files?, expect?, dry?} ($1/$2 captures) | " ++
    "steps={{find, with, regex?, kinds?}|{insert, after?|before?, last?, unless?}|{delete}} " ++
    "(after/before/unless are regex; unless is file-wide; missing anchor skips; exceeding max_files throws & writes nothing). " ++
    "Or chain r:edit{...} / refs:rename(\"new\", {max_files=30}).\n" ++
    "- write{path, content} -> string receipt (not table; creates/replaces); " ++
    "write{path, append=\"text\"}.\n" ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} -> {ok,exit,text,stdout,stderr}: " ++
    "argv list, no shell (add/commit/mv/rm/push; opts: dir, expect=\"any\"; string ops on " ++
    ".stdout, not g:split); report mode: help{load=\"git\"}.\n" ++
    RUN_LINE ++
    LUA_LINE;
pub const DIRECT_CORE_RO =
    "\n" ++
    "Core read tools (-> table with .text unless noted string):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} -> {ok,exit,text,stdout,stderr}: " ++
    "argv list, no shell (log/diff/show; opts: dir, expect=\"any\"; string ops on .stdout, " ++
    "not g:split); report mode: help{load=\"git\"}.\n" ++
    RUN_LINE ++
    LUA_LINE ++
    "\n" ++
    "Read-only role: edits, writes, and git writes are refused (including shell/io/os); report " ++
    "the needed change.";
pub const DIRECT_JIT =
    "\n" ++
    "More: stat{path}, disk_free{path?}, db{from=\"procs\"} (details: signature(\"name\")).\n" ++
    "On-demand help{} -> string (deduped per session): " ++
    "help{db=\"session\"|\"project\"|\"planner\"|\"ymir\"} | help{load=\"http\"} | " ++
    "help{topics=true} | help(\"word\") | signature(\"name\") | contract(\"name\"). " ++
    "Topics: db, db_session, db_project, db_planner, db_ymir, data, regex, expect, plan, waits, " ++
    "git, lessons, workflow, http.";
pub const DIRECT_DELEGATE_MAIN =
    "\n" ++
    "Delegation: all delegation runs via workflows; starts return .run " ++
    "(str) immediately; child end = mail; task = full brief.\n" ++
    "Discover -> workflow.catalog{match?, tag?, tier?:\"project\"|\"user\"|\"bundled\"} -> " ++
    "{workflows,count,text} (bundled: " ++ BUNDLED_WORKFLOW_NAMES ++
    "; authoring/tiers: help{load=\"workflow\"}).\n" ++
    "Run -> workflow.start{name|path|code, args?} -> {run,text} (path for .zon/.lua file, " ++
    "code for Lua; e.g. workflow.start{name=\"lane\", args={task=\"...\"}}; lane = code + " ++
    "check + independent review; solo = code + check; tdd = red-green-review; " ++
    "issue_factory = loop issues -> nested lane).\n" ++
    "Plan (survives folds, <=8 steps): plan{title=\"...\", steps={...}} | " ++
    "plan{step=N, state=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\"} | " ++
    "plan{action=\"list\"|\"get\"|\"check\", id=N} " ++
    "(never pass both id and plan; full schema: help{load=\"plan\"}).\n" ++
    "Ask: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}}}} -> string " ++
    "(kinds/opts: signature(\"ask_user\")). " ++
    "Msg: msg{to, text} -> {resumed?,text} (resumes ended child).\n" ++
    wait_forms("workflow.start");
pub const DIRECT_MAIN_RESTRICTED =
    "\n" ++
    "Coordination: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}}}} -> string " ++
    "(signature(\"ask_user\")); local m = wait{mail=true, seconds?=30} -> {woke,text,why?}.";

pub const DIRECT_DELEGATE_ORCHESTRATOR =
    "\n" ++
    "Delegation: discover workflows via workflow.catalog{match?, tag?, " ++
    "tier?:\"project\"|\"user\"|\"bundled\"} and run via workflow.run{name|path|code, args?} " ++
    "-> {run,text} (e.g. workflow.run{name=\"lane\", args={task=\"...\"}}; bundled .zon: " ++
    BUNDLED_WORKFLOW_NAMES ++ "; help{load=\"workflow\"} | " ++
    "skill{load=\"workflow-authoring\"}). " ++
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
