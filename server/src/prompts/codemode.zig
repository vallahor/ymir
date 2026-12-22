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
pub const HEAD_CALLS = HEAD_CALLS_PRE ++ "edit{}, write{}, mv{}, cp{}, mkdir{}, rm{}, " ++ HEAD_CALLS_POST;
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
    "task:string, query?:table, query_skip?:string, slices?:string[], " ++
    "issues?:string[], workflows?:string[]";

/// One summary line for each bundled `.zon` workflow: "\n  NAME: summary".
pub const NATIVE_WORKFLOW_ARGS =
    "\n  adversarial: red-team/blue-team hardening " ++
    "(build -> red_team -> blue_team -> check -> judge)." ++
    "\n  debate: parallel multi-perspective debate " ++
    "(proposer/critic/simplifier) -> judge synthesis + gate." ++
    "\n  design: architecture design exploration + human approval gate." ++
    "\n  docs: documentation author stage in an isolated worktree." ++
    "\n  fanout: loop slices through nested lane workflows + final review." ++
    "\n  investigate: read-only root-cause investigation." ++
    "\n  issue_factory: bounded loop processing args.issues via nested lane workflows." ++
    "\n  judge: isolated code -> check -> independent LLM-as-a-Judge " ++
    "eval scorer + bounded rework." ++
    "\n  lane: isolated code -> check -> independent review + bounded rework." ++
    "\n  pipeline: compose args.workflows sequentially, forwarding outputs between stages." ++
    "\n  race: speculative parallel BEAM race (any_ok + cancel_losers) -> check -> review." ++
    "\n  review: single read-only independent code review." ++
    "\n  review_panel: parallel 3-lens review (policy, tests, behavior)." ++
    "\n  solo: single code agent -> check + bounded rework." ++
    "\n  tdd: red-green-refactor loop (failing test -> fix -> check -> review).";

/// The multi-agent hierarchy, for the workflow and subagent help topics.
pub const HIERARCHY =
    "Workflow model (3-tier declarative .zon + BEAM actor runtime):\n" ++
    "  - Discovery: workflow.catalog{} lists available .zon/.lua workflows across " ++
    ".ymir/workflows/ > ~/.ymir/workflows/ > bundled defaults.\n" ++
    "  - Execution: workflow.start{name|path|code, args?} (main, async; end comes as mail) " ++
    "or workflow.run{name|path|code, args?, inline?} (durable journaled replay).\n" ++
    "  - Actor sync: wait{runs, mode?=\"all\"|\"any\", timeout_ms?}, " ++
    "msg{to, text}, cancel{run, reason?}.\n" ++
    "  - Specializations: .ymir/specializations/<name>.zon > ~/.ymir/specializations/<name>.zon " ++
    "(mode=.append|.replace, prompt, commands, skills, model, effort) + " ++
    "stage agent_defaults/instructions/commands/skills.\n" ++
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
    .{ "mv", "local r = mv{\"src/old.zig\", \"src/new.zig\"}; text(r.text)" },
    .{ "cp", "local r = cp{\"-r\", \"src/a\", \"src/b\"}; text(r.text)" },
    .{ "mkdir", "local r = mkdir{\"-p\", \"tmp/out\"}; text(r.text)" },
    .{ "rm", "local r = rm{\"-rf\", \"tmp/out\"}; text(r.text)" },
    .{ "chmod", "local r = chmod{\"+x\", \"scripts/run.sh\"}; text(r.text)" },
    .{ "ln", "local r = ln{\"-s\", \"src/a.zig\", \"link.zig\"}; text(r.text)" },
    .{ "touch", "local r = touch{\"tmp/a\", \"tmp/b\"}; text(r.text)" },
    .{ "du", "local r = du{\"-d\", \"1\", \".\"}; text(r.text)" },
    .{ "sha256", "local r = sha256{\"zig-out/bin/ymir\"}; text(r.text)" },
    .{ "which", "local w = which{\"zig\", \"rg\", \"git\"}; text(w.text)" },
    .{ "diff", "local d = diff{\"-u\", \"a.txt\", \"b.txt\"}; text(d.patch)" },
    .{ "tar", "local r = tar{\"-tzf\", \"release.tar.gz\"}; text(r.text)" },
    .{ "unzip", "local r = unzip{\"-l\", \"bundle.zip\"}; text(r.text)" },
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
    .{ "re", "local m = re.match(line, [=r[fn (\\w+)]=r]); if m then print(m) end" },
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

/// The read{} line of the query block: 1 line per mode with exact result fields.
const READ_SHAPES =
    "- read{path, lines?={a,b}|{{a,b},..}, tail?<=2000, json?|jsonl?} " ++
    "(.text has N#tag; .content/.lines raw; .lines/.entries/.items are plain lists: #, [i], : " ++
    "ok):\n" ++
    "  path=\"a\" -> {path,content,text,lines,total,first,last} " ++
    "(<=800L/48KiB else lines=/symbols{body=true}; with lines={a,b}, .lines[1] is line a)\n" ++
    "  lines={{a,b},..} -> {entries={{first,last,content,lines,text}},text,total} " ++
    "(NO top-level .lines)\n" ++
    "  path={\"a\",\"b\"} or r:read(opts?) -> " ++
    "{items={{path,content,text,total,first,last}},paths,text} (<=400L/file)\n" ++
    "  json=true -> {path,data,json,content,text} | " ++
    "jsonl=true -> {rows,items,content,text}\n";
/// The grep{} line of the query block.
const GREP_LINE =
    "- grep{pattern=\"re\"|{\"a\",\"b\"}, path?, glob?, regex?=true, icase?, extract?, " ++
    "multiline?, " ++
    "kinds?={\"code\"|\"comment\"|\"string\"}, context?, body?, binary?} -> " ++
    "#ref:Collection {path,dir,line,col?,text,match,cap1?,captures?,end_line?,test_block?," ++
    "<named>?} " ++
    "(+ .paths). " ++
    "(?<k>..)->row.k; regex=false literal; extract=true: 1 row/match (match+<k>); " ++
    "multiline auto on (?s)/\\n; body=true: enclosing defs with N#tag (no " ++
    "extract/lookaround/named); skips binary and >4 MiB files; binary=true searches them " ++
    "(1 excerpt/match).\n";
const RUN_LINE =
    "- run{cmd=\"str\"|{...}, cwd?, timeout?, background?, expect?=\"ok\"|\"any\"|\"fail\"} -> " ++
    "{ok,exit,state,text,tail,ms,job?} (NO .stdout--use .text/.tail; ok iff exit==0, no throw; " ++
    "prefer timeout=N over background=true; jobs: help{load=\"waits\"}).\n";
/// Core-tool signature lines injected dynamically when the project has checkers / test runners.
pub const CHECK_TOOL_LINE =
    "- check{paths?} -> {ok,report,text,items} (fast lint/typecheck; no throw; " ++
    "prefer over run{}; omit paths=uncommitted).\n";
pub const TESTS_TOOL_LINE =
    "- tests{packages?, names?, seconds?} -> {ok,passed,failed,skipped,failures,text,exit} " ++
    "(no throw; ok=true on packages means all ran--don't re-run w/ names=).\n";
pub const VERIFY_RECIPE_BOTH =
    "- Edit + verify in 1 call: `local c = check{paths={...}}; if not c.ok then return " ++
    "{check=c} end; " ++
    "local t = tests{packages={...}}; return {check_ok=true, tests={ok=t.ok, passed=t.passed, " ++
    "failed=t.failed, failures=t.failures}}`\n";
pub const VERIFY_RECIPE_CHECK =
    "- Verify: check{paths={p}} (or e:check()) in the same script after editing\n";
pub const VERIFY_RECIPE_TESTS =
    "- Verify: 1 tests{packages=...} call in the same script as the final edit (if ok=true, " ++
    "stop)\n";
/// Lua & regex notes of both cores (syntax + re.* contract inline; extra in help{load="regex"}).
const LUA_LINE =
    "\nLua & Regex: skill{load=\"name\"}->str; json.encode(v), " ++
    "try(json.decode(s)):or_else(fb), json.array{}; s:trim/replace/starts_with/ends_with/contain" ++
    "s.\n" ++
    "Regex (linear RE2+lookaround [variable-length lookbehind OK] in grep{}, symbols{match=}, " ++
    ":where{col={match=...}}, :extract, bulk regex edit, re.*; write in [=r[..]=r], NEVER Lua " ++
    "%w; " ++
    "throws on backrefs \\1 or >32 groups; `.` matches \\n in re.* [use (?-s) or [^\\n]] but " ++
    "NOT in grep{}; " ++
    "flags (?i)(?m)(?s)(?x) or flags=\"imsxb\"; help{load=\"regex\"}):\n" ++
    "  s:re_X(...) == re.X(s,...) EXCEPT s:re_gsub->str (1-val, chainable!). " ++
    "re.unescape(s) decodes \\n\\r\\t\\\\\"' \\xHH \\u{H+}.\n" ++
    "  re.match(s,pat,init?,flags?)->str|c1,c2|nil (multi-return, ^ anchors) | " ++
    "re.find(s,pat,init?,flags?)->s,e,c1..|nil (1-based bytes) | " ++
    "re.find_all(s,pat,flags?)->list (always {}, never nil; 0 grp->str; 1 grp->cap1; " ++
    ">=2/named->{[1..N],<k>=...}) | " ++
    "re.gsub(s,pat,repl,n?,flags?)->str,count (2-val: wrap (re.gsub(...)) in tables; " ++
    "repl %0-%9/%%|tbl|fn [tbl/fn gets cap1..]).";
/// The query sources shared by both cores (all return #ref:Collection).
const CORE_QUERY =
    "- files{path?, glob?, depth?} -> #ref:Collection {path,dir,name,ext(no dot),lang,lines," ++
    "bytes,mtime(epoch),kind,depth} " ++
    "(depth= adds dirs; test files: glob=\"*_test.go\" only, \"!*_test.go\" without).\n" ++
    "- symbols{kind?=\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", path?, glob?, name?, " ++
    "match?, body?, context?, lang?} -> " ++
    "#ref:Collection (AST+fallback, skips comments/strings; name=\"fn\"|{\"fn\",\"Type\"}; " ++
    "match=\"a|b\"; " ++
    "body=true adds N#tag .text + raw d.body; context=0..10).\n" ++
    "  All kinds have {path,dir,line,test_block} plus (test_block: the row is in a Zig test or " ++
    "a Rust #[test]; in other languages only a glob selects tests):\n" ++
    "  defs: end_line,lines,name,kind(function|method|struct|class|interface|type|enum|union|" ++
    "constant|variable|module|test|section(Rust mod, impl); kind=\"fn\" = function+method)," ++
    "enclosing(parent type; top=\"\")\n" ++
    "  calls: callee(as written),receiver(text before the last . or ::; \"\" for a bare call)," ++
    "leaf(->defs.name),resolved_callee(expands Zig aliases; else = callee),resolved_path," ++
    "is_external(std/builtin/ext),enclosing,text\n" ++
    "  callers: enclosing,callee,text | refs: name,enclosing,kind(definition|call|use),text; " ++
    "also imported names, functions passed as values, JSX <Tag> (calls has none of these)\n" ++
    "  imports: target(module as written; also `export .. from`),alias," ++
    "kind,module; resolved_path,resolved_dir,is_external are right for Zig only\n" ++
    "  Syntax only, no types: a join on leaf also counts same-named functions of other modules " ++
    "(recipe).\n" ++
    "  Grammars: Zig C C++ C# Go Rust Python JS TS TSX Java PHP Ruby Lua Odin Bash (no refs: " ++
    "PHP, Bash; no imports: Odin, Bash).\n" ++
    "- db{target?=\"session\"|\"project\"|\"planner\"|\"ymir\"|\"<path.db>\", from?, sql?, " ++
    "args?, of?, schema?} -> " ++
    "#ref:Collection (full ORM pushdown; NEVER pass target= with from=; args={...} binds ?; " ++
    "runs/reports/handoffs scope to current session tree--pass of=sid for another; " ++
    "timestamps=epoch; full cols: schema=true):\n" ++
    "  runs{id,name,state(running|done|failed|cancelled|died),cause,parent,created,ended,task," ++
    "model,agent,role,kind,turns,cost,error,branch,answer}\n" ++
    "  reports{run,at,status(pass|issues|blocked),summary} | handoffs{run,status,summary,body," ++
    "issues,not_checked,created}\n" ++
    "  backlog{id,kind(task|question),text,state(open|done|blocked),run,rank,session,decision," ++
    "answer,created,updated}\n" ++
    "  lessons{id,topic,title,symptom,cause,fix,body,paths,text,verified_commit} | " ++
    "commits{hash,short_hash,author,date,subject,files_count,insertions,deletions}\n" ++
    "  sessions|plans|procs (cols: schema=true).\n";

/// Crisp mental-model header: Flow, Rules & Traps, Errors, and Closed-World rules.
pub const DIRECT_INTRO =
    "Lua 5.4 over bare Ymir globals (no require/os.execute/io.popen); fresh VM/call (store(k," ++
    "v)/load(k) persists).\n" ++
    "Flow: 1-stmt/line, no comments; consecutive read/grep/files/symbols run parallel, effects " ++
    "in order; " ++
    "end `return {k=v}` (nil omitted; text()/print()->nil). " ++
    "If you can name every path, module and column now, send one exact script. If you cannot, " ++
    "first send one scout: 2-4 different cheap queries in one call (not variants of one " ++
    "query), each `:limit(12)`; then the exact script. Full list if asked, else top 15. Cap " ++
    "output (:count()/:limit(20)/narrow path/glob; no >100-row/L raw dumps beside " ++
    "summaries).\n" ++
    "Rules & Traps:\n" ++
    "- `:` methods work on any list, string, tool result, or nil (nil->safe write-tainted empty;" ++
    " " ++
    "parenthesize literals: ({\"a\",\"b\"}):map(f); :or_else(fb|fn) handles nil & error " ++
    "tables).\n" ++
    "- try(expr) (1 expr, lazy special form): ok->val (+ok=true if table); " ++
    "err->{ok=false,text,error,rows={},items={},lines={}} (test r.ok == false; " ++
    "try(e):or_else(fb)). NEVER try() run/git calls.\n" ++
    "- Partial read fail w/ ok siblings: top issues[N] + ok keys " ++
    "(failed=error:...; blocks writes).\n" ++
    "- `..` joins str/num/bool (never ++/+, never tostring(); nil fails).\n" ++
    "- Raw strings: ALWAYS tagged [=x[...]=x] for regex/\\/multi-line ([=r[..]=r] regex, " ++
    "[=e[..]=e] edit; " ++
    "x=any letter whose closing ]=x] is absent from body, pick another letter on clash; no \\ " ++
    "escapes, 1st \\n dropped, " ++
    "close both ]; keys {[([=k[..]=k])]=v}; NEVER [[..]]/[=[..]=]).\n" ++
    "- Throws stop immediately (applied writes stay; resume{run=\"rN\"}). " ++
    "Failed run/git halts next effect unless pass expect=\"any\" or check r.ok/r.exit/r.tail " ++
    "first (help{load=\"expect\"}). " ++
    "retry{attempts=N, fn=fn, delay_ms?=0}; pcall(f, x).\n" ++
    "- Closed world: only listed args/enums and discovered paths/cols/tables exist. " ++
    "Sig: a? opt, a?=v default, a|b pick 1, {{..}} list, ->{a,b?} return. " ++
    "?-fields/absent cols may be nil (r.exit or \"-\"); text/rows/items/lines never nil.";

/// Centralized Collection + #ref:where reference.
const DIRECT_SHAPE =
    "\nCollection (#ref:Collection -- lazy immutable ORM over files/symbols/grep/db/read/lists; " ++
    "NO for/ipairs/pairs/while char/token scanners or list loops, also for effects and literal " ++
    "lists: ({3,4}):map(function(n) return f(n) end), nested -> :flat_map, keys -> " ++
    "t:entries():map(fn(e) e.key,e.value); acc[#acc+1]=x inside :reduce OK):\n" ++
    "  ->{rows,count,total,totals,more,qid,text} (auto-unwrapping .rows/.items/.lines/.entries; " ++
    "lazy chains use .rows[1]/:first(), NEVER xs[1]; ->list results index normally). " ++
    "Bind & branch `local base = files{}|symbols{}|grep{}|db{}`: cached 1x pushdown scan (trust " ++
    "`scan:` complete footers; never re-run).\n" ++
    "  Filter: :where{col=v, col2={op=v}, any={{a=1},{b=2}}, not_={c=3}} | :where(fn(r))\n" ++
    "    #ref:where ops: ne|gt|lt|ge|le|like|not_like|contains|not_contains|icontains|prefix|" ++
    "not_prefix|" ++
    "suffix|not_suffix|one_of|not_in|null=true/false|between={a,b}|within=\"7d\"|\"24h\"|" ++
    "\"30m\"|match|not_match " ++
    "(prefix/suffix/contains/icontains accept str or any-of list; within=epoch).\n" ++
    "    IN/NOT IN subquery: leaf={one_of=defs:pluck(\"name\")} | name={not_in=live:pluck(\"leaf" ++
    "\")} (server-side semi/anti join pushdown).\n" ++
    "  Shape: :select{\"a\", alias=\"col\", calc=fn(r,i)} | :rename{old=\"new\"} | " ++
    ":extend{col=val|fn(r,i)} | :pluck(\"col\")->list\n" ++
    "  Agg: :agg(group?=\"c\"|{\"c1\",\"c2\"}|fn|{alias=fn}, {col=\"count\"|\"count_if(expr)\"|" ++
    "\"count_distinct(f)\"|" ++
    "\"sum(f)\"|\"avg(f)\"|\"min(f)\"|\"max(f)\"|\"first(f)\"|\"collect(f,N?)\"|" ++
    "\"collect_distinct(f,N?)\"}, order?=\"-col\") " ++
    "(nil group->1 row; count_if: f,!f,==/!=/</<=/>/>=,'s',:starts_with/:ends_with/:contains," ++
    "and/or; " ++
    "collect*(f,N?) skips nil/\"\" & renders inline [a;b;c]).\n" ++
    "  Order: :having(pred) | :order_by(\"-col\"|\"col\"|{\"a\",\"-b\"}) (\"-\"=desc) | " ++
    ":offset(k) | :limit(n) | " ++
    ":distinct(k?) | :top_per(group, \"-col\", n) | :window{partition?, order?, limit?, " ++
    "row_number?, rank?, pct?, running_sum?}\n" ++
    "  Join: :inner_join(rhs, {on=..., prefix?, select?, drop_rk?}) | :left_join(rhs, same) " ++
    "(on: \"col\"|{\"a\",\"b\"}|{l=\"r\"}; drop_rk defaults true when l~=r; unmatched=nil) | " ++
    ":union_all(rhs) | :union(rhs)\n" ++
    "  Files/Regex: files{...}:parse_files({json=true}|{jsonl=true}|fn(content,f)->row|rows|" ++
    "nil) " ++
    "(batched, skips binary, no 400L cap, adds path/dir) | " ++
    "files{...}:sections(pat?)->{path,dir,index,line,end_line,header,body,lines,bytes} " ++
    "(default: markdown headings) | " ++
    "xs:extract(col, pat, {keep?}?) (merges named (?<k>...) captures; drops non-matches unless " ++
    "keep=true)\n" ++
    "  Helpers: :map(k|fn)->list | :flat_map(k|fn?)->list | :group_by(k)->map | :index_by(k," ++
    "val?)->map | " ++
    ":contains(v)->bool | :slice(first,last?)->str (lines, NOT list; :sub for chars) | " ++
    ":split(sep?)->list | :join(sep?)->str | :entries()\n" ++
    "  Sinks: :count(pred?)|:sum(k?)->num | :first(pred?)|:last(pred?)|:min_by(k)|" ++
    ":max_by(k)->row? | " ++
    ":any(pred?)|:every(pred)|:none(pred?)->bool | :reduce(init, fn(acc,x,i))->acc\n" ++
    "  Pipes (0-hit no-op): :next() | :all(max_pages?=32) | :read(opts?) | :edit(opts) | " ++
    ":rename(new, {dry?,max_files?,expect?})->edit | e:check() (More: help{load=\"data\"}).";

/// Adjacent query tools + Collection reference shared by all roles.
pub const DIRECT_QUERY =
    "\n\nQuery tools (scope: path?=\".\"|\"f\"|{\"a\",\"b\"}, glob?=\"*.zig,!*_test.zig\"; " ++
    "chain #ref:Collection methods; Pick: code->symbols{} | text/comments->grep{} | " ++
    "many files/>400L/JSON->files{}:parse_files | few files->read{}):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    DIRECT_SHAPE;

const RECIPE_QUERY =
    "- Most used functions of module kit, by files that import it (Zig, Go; for named imports, " ++
    "as in Python, JS or TS, count the import lists as below: an importer can have its own " ++
    "function of that name): local api = symbols{path=\"src/kit\", glob=\"!*_test.*\"}" ++
    ":where{kind=\"fn\"}; local users = symbols{kind=\"imports\", path=\"src\", " ++
    "glob=\"!*_test.*\"}:where{target={contains=\"kit\"}}; return { top = " ++
    "symbols{kind=\"calls\", path=\"src\", glob=\"!*_test.*\"}:where{is_external=false, " ++
    "leaf={one_of=api:pluck(\"name\")}, path={one_of=users:pluck(\"path\")}}:agg({\"receiver\"," ++
    "\"leaf\"}, {calls=\"count\", files=\"count_distinct(path)\"}, \"-calls\"):limit(15) }\n" ++
    "- Never used, in the whole repository; a use is a name in an import list, not an equal " ++
    "word: local icons = grep{pattern=[=r[^export const (?<name>\\w+)]=r], " ++
    "path=\"src/icons.ts\", extract=true}; local used = " ++
    "grep{pattern=[=r[(?s)\\{([^{}]*)\\}\\s*from\\s*[\"'][^\"']*/icons[\"']]=r], " ++
    "kinds={\"code\"}, extract=true}:flat_map(function(r) return " ++
    "r.cap1:re_find_all([=r[\\w+]=r]) end); return { dead = " ++
    "icons:where{name={not_in=used}}:select{\"name\",\"line\"} }\n" ++
    "- NO->DO: for/ipairs->xs:where(p):map(f) | " ++
    "scan->s:re_find_all([=r[(?m-s)^.*p.*$]=r])/:reduce(a,fn) | " ++
    "count/map->:agg()/:entries() | io->path=ps\n";
/// The recipes of a role that edits.
pub const DIRECT_PATTERNS_EDIT =
    "\n\nRecipes (1 call each):\n" ++
    RECIPE_QUERY ++
    "- Edit (fresh \"N#tag\" from read/grep/symbols{body=true}; batch in edits={}; insert via " ++
    "line+before|after): " ++
    "edit{path=p, edits={{line=\"a#tag\", replace=[=e[...]=e]}, " ++
    "{lines={\"b#tag\",\"c#tag\"}, replace=[=e[...]=e]}, " ++
    "{line=\"d#tag\", after=[=e[...]=e]}}}\n";

/// The recipes of a read-only role.
pub const DIRECT_PATTERNS_RO =
    "\n\nRecipes (1 call each):\n" ++
    RECIPE_QUERY ++
    "- Batch diff: return { hits = grep{pattern=\"sym\", path=\"src\"}, " ++
    "diff = git{staged=true, hunks=true} }\n";

pub const DIRECT_CORE_EDIT =
    "\nEdit, FS & Exec tools:\n" ++
    "- edit (positional OR bulk, NEVER mix) -> {ok,text,files_changed,edits_applied," ++
    "changed_paths,by_file?,written}:\n" ++
    "  positional: edit{path, lines={a,b}|{\"a#tag\",\"b#tag\"}|line=N|\"N#tag\", replace|" ++
    "before|after, " ++
    "edits?, seen?, force?, dry?} (replace=\"\" deletes; \"\\n\" blank; before/after take line= " ++
    "only; seen=true uses plain int lines).\n" ++
    "  bulk: edit{path?, glob?, qid?, find, with, regex?=false, kinds?, max_files?, expect?, " ++
    "dry?} ($1..$9/$$ captures, NOT %1).\n" ++
    "- write{path, content} -> string receipt (NOT table); write{path, append=\"text\"}.\n" ++
    "- FS & Utils (no shell; argv or named keys; verdicts in ok/found/changed/failed never " ++
    "throw--only usage/IO/policy throws; flags/fields: help{load=\"fs\"}):\n" ++
    "  mv|cp|mkdir|rm|chmod|ln|touch ->{ok,op,paths,count,dry,text,error?} | stat{path} | " ++
    "disk_free{path?}\n" ++
    "  du|sha256|which{...}(found,path?)|diff{\"-u\",\"a\",\"b\"}|diff{a_text=,b_text=}(changed," ++
    "patch)|tar|unzip ->{ok,text,...}.\n" ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?, expect?} -> {ok,exit,text,stdout,stderr} " ++
    "(string ops on .stdout; help{load=\"git\"}).\n" ++
    RUN_LINE ++
    LUA_LINE;

pub const DIRECT_CORE_RO =
    "\nRead FS & Exec tools:\n" ++
    "- Read FS & Utils (no shell; argv or named keys; verdicts in ok/found/changed/failed never " ++
    "throw; flags/fields: help{load=\"fs\"}): " ++
    "stat{path} | disk_free{path?} | du|sha256|which{...}(found,path?)|diff{\"-u\",\"a\",\"b\"}|" ++
    "diff{a_text=,b_text=}(changed,patch)|" ++
    "tar{\"-tzf\",...}|unzip{\"-l\",...} (extract/create write-gated).\n" ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?, expect?} -> {ok,exit,text,stdout,stderr} " ++
    "(log/diff/show; string ops on .stdout; help{load=\"git\"}).\n" ++
    RUN_LINE ++
    LUA_LINE ++
    "\nRead-only role: edits, writes, and git writes are refused (including shell/io/os); " ++
    "report the needed change.";

pub const DIRECT_JIT =
    "\n\nHelp: help{db=\"session\"|\"project\"|\"planner\"|\"ymir\"} | help{load=\"http\"} | " ++
    "help{load=topic} (data|regex|expect|plan|waits|git|fs|lessons|workflow|http) | " ++
    "help{topics=true} | help(\"word\") | signature(\"name\") | contract(\"name\").";

pub const DIRECT_DELEGATE_MAIN =
    "\nDelegation (async workflows; child end=mail; NEVER poll): " ++
    "workflow.catalog{match?,tag?,tier?=\"project\"|\"user\"|\"bundled\"}->{workflows,count," ++
    "text} | " ++
    "workflow.start{name|path|code,args?}->{run,text} (e.g. name=\"lane\",args={task=\"...\"}) |" ++
    " " ++
    "workflow.wait{ids={...}} | workflow.{status,cancel,handoff,list,cleanup,resume,patch} " ++
    "(help{load=\"workflow\"}).\n" ++
    "plan{title,steps={\"...\"}} | plan{step=N,state=\"todo\"|\"active\"|\"done\"|\"skipped\"|" ++
    "\"blocked\"} | " ++
    "plan{action=\"list\"|\"show\"|\"drop\",id=N} (help{load=\"plan\"}) | " ++
    "ask_user{questions={{question,options}}}->str | msg{to,text}->{resumed?,text} | " ++
    "wait{mail=true,seconds?=30} | wait_for{job=J}.";

pub const DIRECT_MAIN_RESTRICTED =
    "\nCoordination: ask_user{questions={{question,options}}}->str (signature(\"ask_user\")); " ++
    "local m = wait{mail=true,seconds?=30}->{woke,text,why?}.";

pub const DIRECT_DELEGATE_ORCHESTRATOR =
    "\nDelegation (async workflows; child end=mail; NEVER poll): " ++
    "workflow.catalog{match?,tag?,tier?=\"project\"|\"user\"|\"bundled\"}->{workflows,count," ++
    "text} | " ++
    "workflow.run{name|path|code,args?}->{run,text} (e.g. name=\"lane\",args={task=\"...\"}) | " ++
    "workflow.wait{ids={...}} | workflow.{status,cancel,handoff,list,cleanup,resume,patch} " ++
    "(help{load=\"workflow\"} | skill{load=\"workflow-authoring\"}).\n" ++
    "msg{to?=parent,text}->{resumed?,text} | wait{mail=true,seconds?=30} | wait_for{job=J}.\n" ++
    done_guidance(.orchestrator);

/// The tail of a subagent or an oracle: only the calls that report back to its caller.
pub const DIRECT_SUBAGENT =
    "\nSession: msg{to?=parent,text}->{resumed?,text} | " ++
    "local m = wait{mail=true,seconds?=30}->{woke,text,why?} | " ++
    "wait_for{job=J,seconds?=120} (help{load=\"waits\"}).";
pub const DIRECT_SUBAGENT_REPORT = DIRECT_SUBAGENT ++ "\n" ++ done_guidance(.generic);
pub const DIRECT_ORACLE = DIRECT_SUBAGENT;
