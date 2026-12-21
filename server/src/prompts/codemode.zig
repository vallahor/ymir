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

/// The read{} line of both cores: 1 line per mode with exact result fields.
const READ_SHAPES =
    "- read{path, lines?={a,b}|{{a,b},{c,d}}, tail?, json?|jsonl?} -> table (.text has N#tag):\n" ++
    "  path=\"a\" -> {path,content,text,lines,total,first,last} (whole <=800L/48KiB; " ++
    ">800L use lines={a,b} or symbols{body=true}; " ++
    "lines={a,b} -> .lines is 1-based str array from first; " ++
    "lines={{a,b},...} -> {entries={{first,last,content,lines,text}},text,total} " ++
    "with no top-level .lines; tail<=2000).\n" ++
    "  path={\"a\",\"b\"} (or r:read(opts?)) -> " ++
    "{items={{path,content,text,total,first,last}},paths,text} (<=400L/file).\n" ++
    "  json=true -> {path,data,json,content,text}; " ++
    "jsonl=true -> {rows,items,content,text}.\n";
/// The grep{} line of both cores.
const GREP_LINE =
    "- grep{pattern, path?, glob?, regex?=true, icase?, extract?, multiline?, kinds?={\"code\"|\"comment\"|" ++
    "\"string\"}, context?, body?} -> #ref:Collection of {path,line,col?,text,match,cap1?,captures?,end_line?,<named>?}: " ++
    "text/regex/strings/comments/logs (use symbols{} for code). pattern=\"re\"|{\"a\",\"b\"} (RE2+lookaround+(?<k>...)->row.k; " ++
    "regex=false literal; icase=true case-insensitive); extract=true (1 row/match, sets row.match+row.<k>); multiline=true (auto on (?s)/\\n); " ++
    "body=true returns enclosing defs with N#tag (no extract/lookaround/(?<k>)).\n";
const RUN_LINE =
    "- run{cmd=\"str\"|{...}, cwd?, timeout?, background?, expect?=\"ok\"|\"any\"|\"fail\"} -> " ++
    "{ok,exit,state,text,tail,ms,job?} (no .stdout -- use .text/.tail; ok iff exit==0, no throw; " ++
    "prefer timeout=N over background=true; jobs: help{load=\"waits\"}).\n";
/// Core-tool signature lines injected dynamically when the project has checkers / test runners.
pub const CHECK_TOOL_LINE =
    "- check{paths?} -> {ok,report,text,items}: fast compiler/type/lint diagnostics (no throw; " ++
    "prefer over run{} while editing; omit paths for uncommitted changes).\n";
pub const TESTS_TOOL_LINE =
    "- tests{packages?, names?, seconds?} -> {ok,passed,failed,skipped,failures,text,exit}: " ++
    "structured test runner (packages= build/test step or pkg names; no throw; " ++
    "ok=true on packages means all tests ran -- do not re-run with names=).\n";
pub const VERIFY_RECIPE_BOTH =
    "- Edit + verify in 1 call: `local c = check{paths={...}}; if not c.ok then return {check=c} end; " ++
    "local t = tests{packages={...}}; return {check_ok=true, tests={ok=t.ok, passed=t.passed, failed=t.failed, failures=t.failures}}`\n";
pub const VERIFY_RECIPE_CHECK =
    "- Verify: check{paths={p}} (or e:check()) in the same script after editing\n";
pub const VERIFY_RECIPE_TESTS =
    "- Verify: 1 tests{packages=...} call in the same script as the final edit (if ok=true, stop)\n";
/// Lua & regex notes of both cores (syntax + re.* contract inline; extra recipes in help{load="regex"}).
const LUA_LINE =
    "Lua: ?-fields or absent cols can be nil -> (r.exit or \"-\"); " ++
    "text/rows/items/lines are never nil. skill{load=\"name\"} -> str.\n" ++
    "  Strings/JSON: s:trim/replace/starts_with/ends_with/contains; " ++
    "s:re_find_all(pat,flags?)->list | s:re_gsub(pat,repl,n?,flags?)->str (1 return value, chainable!) | " ++
    "s:re_match(pat) | re.unescape(s) (decodes \\n \\r \\t \\\\ \\\" \\' \\xHH \\u{H+}); " ++
    "json.encode(v), json.decode(s) (wrap in try(json.decode(s)):or_else(fb)), json.array{}.\n" ++
    "Regex (linear-time RE2+ext; unanchored in grep{}, symbols{match=}, " ++
    ":where{col={match=...}}, :extract, bulk regex edit, re.*; write in [=r[...]=r], never Lua %w):\n" ++
    "  Syntax: \\d \\w \\s \\b \\A \\z \\xHH \\u{H+}, " ++
    "(?:...) (?<k>...) (?=...) (?!...) (?<=...) (?<!...) (variable-length lookbehind OK), " ++
    "*? +? ?? {n,m}. In re.* `.` matches \\n by default (use (?-s) or [^\\n]); " ++
    "grep{} defaults `. != \\n`. Inline (?i)(?m)(?s)(?x) or re.* flags=\"imsxb\"; " ++
    "\\p{...}/\\P{...}/\\pL, POSIX, (?x) details: help{load=\"regex\"}.\n" ++
    "  Limits (throws): no backrefs (\\1..\\9); max 32 capture groups (named count).\n" ++
    "  re.*: re.match(s,pat,init?,flags?)->str|c1,c2|nil (multiple returns, NOT a table; " ++
    "^ anchors to start);\n" ++
    "    re.find(s,pat,init?,flags?)->s,e,c1,...|nil (1-based inclusive byte offsets);\n" ++
    "    re.find_all(s,pat,flags?)->list (always {}, never nil; 0 grp: match str; 1 unnamed: cap1; " ++
    ">=2/named: {[1..N],<k>=...}, unmatched group is nil);\n" ++
    "    re.gsub(s,pat,repl,n?,flags?)->str,count (2 values: wrap (re.gsub(...)) in tables, or use 1-value s:re_gsub(...); " ++
    "repl %0-%9/%%|tbl|fn [tbl/fn gets cap1.. or match if 0 grp; nil keeps match]);\n" ++
    "    re.gmatch(s,pat,flags?)->iter (prefer re.find_all; string.* uses Lua % patterns; " ++
    "literal: s:contains, s:find(sub,1,true), s:replace, grep{regex=false}).\n";
/// The query sources shared by both cores (all return #ref:Collection).
const CORE_QUERY =
    "- files{path?, glob?, depth?} -> #ref:Collection of {path,dir,name,ext,lang,lines,bytes,mtime(epoch),kind,depth,in_test} " ++
    "(files only; depth= adds dirs; ext has no dot e.g. \"zig\"; in_test covers *_test.*, /testing/, /testdata/, /fixtures/, /bench/).\n" ++
    "- symbols{kind?=\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", path?, glob?, name?, match?, body?, context?, lang?} -> #ref:Collection: " ++
    "DEFAULT for code queries (AST+fallback; skips comments/strings). name=\"fn\"|{\"fn\",\"Type\"}; match=\"a|b\"; body=true adds N#tag .text + d.body; context=0..10.\n" ++
    "  defs:{path,dir,line,end_line,lines,name,kind(fn|struct|enum|const|var|test; fn includes methods),enclosing,pub,in_test} (top-level enclosing=\"\")\n" ++
    "  calls:{path,dir,line,resolved_callee,resolved_path,callee,receiver,leaf(->defs.name),is_external,in_test,enclosing,text} " ++
    "(resolved_callee expands per-file imports & chained local aliases like const a=m.sub; a.fn()->m.sub.fn; " ++
    "is_external=true for std/builtin/c/sdl/external libs; resolved_path=imported repo path or \"\" for local/method receivers like ctx.refresh; " ++
    "in_test covers test blocks and test/spec/fixture/bench paths)\n" ++
    "  callers:{path,dir,line,enclosing,callee,in_test,text} (snippet alias also present)\n" ++
    "  refs:{path,dir,line,name,enclosing,kind(definition|call|use),in_test,text}\n" ++
    "  imports:{path,dir,line,target,alias,kind,resolved_path,resolved_dir,module,is_external,in_test}.\n" ++
    "- db{target?=\"session\"|\"project\"|\"planner\"|\"ymir\"|repo_db, from?, sql?, args?, of?, schema?} -> #ref:Collection " ++
    "(full ORM :where/:where_any/:agg/:having/:order_by/:limit parity; NEVER pass target= with from=; args={...} binds ?; " ++
    "runs/reports/handoffs scope to current session tree by default -- pass of=sid from db{from=\"sessions\"} for another session, e.g. db{from=\"runs\", of=sid}; inspect via help{db=...} or schema=true):\n" ++
    "  sessions: {id,title,project,status,created(epoch),updated(epoch),locked} | " ++
    "runs: {id,name,state(running|done|failed|cancelled|died),cause,parent,orchestrator,created(epoch),ended(epoch),plan,step,task,model,agent,role,kind,strategy,turns,retries,cost,error,branch,answer}\n" ++
    "  reports: {run(->runs.id),at(epoch),status(pass|issues|blocked),summary} | " ++
    "handoffs: {run(->runs.id),status(pass|issues|blocked),summary,body,issues,not_checked,created(epoch)}\n" ++
    "  plans: {id,title,summary,state(open|done),session,cwd,created(epoch),updated(epoch)} | " ++
    "backlog: {id,kind(task|question),text,state(open|done|blocked),run,rank,session,decision,answer,created(epoch),updated(epoch)}\n" ++
    "  lessons: {id,topic,title,symptom,cause,fix,body,paths,text,created(epoch),updated(epoch),verified_commit}\n" ++
    "  commits: {hash,short_hash,author,email,date(epoch),subject,files_count,insertions,deletions} | " ++
    "procs: {pid,ppid,pgid,state(ps R|S|I|T|Z),etime,name,cmd,job,owned,rss_kb}.\n";
/// The 3 waits and run management calls for roles that delegate.
fn wait_forms(comptime starter: []const u8) []const u8 {
    return "Waits (never poll; help{load=\"waits\"}): wait{mail=true, seconds?=30} | workflow.wait{ids={...}} (" ++
        starter ++ " .run IDs) | wait_for{job=J}.\n" ++
        "Manage: workflow.status/cancel/handoff/list/cleanup/resume/patch (help{load=\"workflow\"}).";
}

/// Crisp mental-model header: VM extensions, Flow, Errors, and Closed-World rules.
pub const DIRECT_INTRO =
    "Lua 5.4 over bare Ymir globals (no require/os.execute/io.popen).\n" ++
    "Flow: terse 1-stmt/line Lua, no comments; fresh VM per call (store(k,v)/load(k) persists); " ++
    "consecutive read{}, grep{}, files{}, symbols{} run in parallel & effects run in order; " ++
    "end with `return { k = v, ... }` (nil omitted; text()/print() return nil). Each call is " ++
    "a full program: combine parallel queries, relational pushdown " ++
    "(:where/:reject/:agg/:join_by/:anti_join), and Lua 5.4 to compute the exact answer in 1 " ++
    "call; once you have the data needed, act immediately (answer or edit) without extra " ++
    "discovery. Never return raw multi-hundred-row files{} listings or >100L read{} dumps " ++
    "alongside summary tables -- use :count(), :take(N), symbols{kind=\"defs\"}, or filtered " ++
    "lines so nothing hits truncation; narrow path/glob when the target area is known.\n" ++
    "VM: (a) `:` calls Collection/string helpers as methods on any list, string, tool result, " ++
    "or nil local/field/call (parenthesize literals: ({\"a\",\"b\"}):map(f); nil data/" ++
    "pure-string methods return safe empties with write-taint; :or_else(fb) works on any " ++
    "value). " ++
    "(b) try(expr) (1 expr): ok -> val (+ok=true if table); " ++
    "err -> {ok=false,text,error,rows={},items={},lines={}} " ++
    "(test r.ok == false; primitives: try(expr):or_else(fb)). " ++
    "(c) `..` joins str/num/bool (never ++/+, never tostring(); nil fails). " ++
    "(d) Raw strings: ALWAYS use tagged [=tag[...]=tag] for regex, backslashes, and multi-line text " ++
    "(1-letter role tag absent from body: [=r[...]=r] regex, [=e[...]=e] edit, [=s[...]=s] text; " ++
    "no \\ escapes, 1st \\n dropped; close with both ], e.g. {replace=[=e[...]=e]}; " ++
    "never [[...]] or [=[...]=]; table keys: {[([=k[...]=k])]=v}).\n" ++
    "Traps: never try() run/git calls.\n" ++
    "Errors: throws stop immediately (applied writes stay; resume{run=\"rN\", ...}). " ++
    "Failed run/git stops before next effect unless you pass expect=\"any\" or read " ++
    "r.ok/r.exit/r.tail (expect=\"fail\"/dry: help{load=\"expect\"}). " ++
    "retry{attempts=N, fn=fn, delay_ms?=0}; pcall(f, x).\n" ++
    "Closed world: only listed args, a|b enums, and discovered paths/cols/tables exist. " ++
    "Sig: a? optional, a?=v default, a|b pick 1, {{...}} list, ->{a,b?}.";

/// Centralized Collection + #ref:where reference.
const DIRECT_SHAPE =
    "Collection (#ref:Collection -- Drizzle/Kysely-style declarative immutable lazy ORM over files/AST/grep/db/procs/commits/read/lists; " ++
    "NEVER write for/ipairs/pairs over Collections/lists, loop-built out[#out+1]=... " ++
    "[acc[#acc+1]=x inside :reduce is fine], or while char/token scanners -- " ++
    "compose ORM chains + FP helpers + s:re_gsub/s:re_find_all/re.unescape):\n" ++
    "  files{}, symbols{}, grep{}, db{} return lazy immutable Collection " ++
    "{rows,count,total,totals,more,qid,text} " ++
    "(grep also has paths, dir, in_test; totals={rows,files,groups?}). " ++
    "All methods also work on plain lists, read{}, and strings (auto-unwrapping .rows/.items/.lines/.entries).\n" ++
    "  Lazy & reusable: bind `local base = files{}|symbols{}|grep{}|db{}` and branch " ++
    "`base:where{...}` / `base:agg(...)` / joins freely -- shared scan & source cache push down ops " ++
    "and run each source ONCE without truncating to 1 page " ++
    "(static schema-checked; trust `scan:` complete footers and never re-run a complete scan).\n" ++
    "  SQL / Drizzle / Kysely -> Collection ORM Rosetta Stone:\n" ++
    "    WHERE (AND/OR/NOT)  -> :where{col=v, col2={op=v}, any={{a=1},{b=2}}, not_={c=3}} | :where_any{p1,p2,...} | :reject{...}\n" ++
    "      #ref:where ops: ne|gt|lt|ge|le|like|not_like|contains|not_contains|icontains|prefix|not_prefix|" ++
    "suffix|not_suffix|one_of|not_in|null=true/false|between={a,b}|within=\"7d\"|\"24h\"|\"30m\"|match|not_match " ++
    "(prefix/suffix/contains/icontains accept str or list; within matches (epoch) cols).\n" ++
    "    WHERE col IN/NOT IN -> :where{leaf={one_of=defs:pluck(\"name\")}} | :where{name={not_in=live:pluck(\"leaf\")}} " ++
    "(lazy :pluck() inside one_of/not_in compiles automatically to server-side semi_join/anti_join pushdown!)\n" ++
    "    SELECT / AS / ADD   -> :select{\"a\", alias=\"col\", calc=fn(r,i)} | :rename{old=\"new\"} | :extend{col=val|fn(r,i)} | :pluck(\"col\")->list\n" ++
    "    GROUP BY + AGG      -> :agg(group?=\"c\"|{\"c1\",\"c2\"}|fn|{alias=fn}, {col=\"count\"|\"count_if(expr)\"|" ++
    "\"count_distinct(f)\"|\"sum(f)\"|\"avg(f)\"|\"min(f)\"|\"max(f)\"|\"first(f)\"|\"collect(f,N?)\"|\"collect_distinct(f,N?)\"}, order?=\"-col\") " ++
    "(nil group -> 1-row; count_if: f, !f, ==/!=/</<=/>/>=, 'str' or \"str\", :starts_with/:ends_with/:contains, and/or; " ++
    "collect* skip nil & \"\", pass N e.g. collect_distinct(path,3) to cap samples; scalar lists render inline in compact CSV `[a;b;c]`).\n" ++
    "    HAVING/ORDER/PAGE   -> :having(pred) | :order_by(k|{\"col\",\"-col2\"}?, \"asc\"|\"desc\"?) (:sort_by) | :offset(k) (:drop) | :limit(n) (:take) | :distinct(k?) (:uniq)\n" ++
    "    TOP-N / WINDOW      -> :top_per(group=\"c\"|{\"c1\",\"c2\"}, order=\"-c\"|{\"c1\",\"-c2\"}, n) (exact n rows/group) | " ++
    ":window{partition?, order?, limit?, row_number?, rank?, pct?, running_sum?}\n" ++
    "    INNER / LEFT JOIN   -> :inner_join(rhs, {on=..., prefix?, select?, drop_rk?}) (:join_by) | :left_join(rhs, {on=..., prefix?, select?, drop_rk?}) " ++
    "(on: \"col\" | {\"a\",\"b\"} | {left_col=\"right_col\"}; drop_rk defaults true when lk~=rk; legacy positional (rhs, lk, rk) also works; unmatched=null).\n" ++
    "    SEMI/ANTI/UNION     -> :semi_join(rhs, lk?, rk?) (:intersect) | :anti_join(rhs, lk?, rk?) (:except) | :union_all(rhs) (:concat) | :union(rhs) (semi/anti push down before :agg/:count)\n" ++
    "    dirsql --on-file    -> files{...}:parse_files(fn(content, f)->rows|row|nil | {json=true|jsonl=true}) (batched, skips binary, no 400L cap, auto-attaches path/dir) | " ++
    "files{...}:sections(pat?)->{path,dir,index,line,end_line,header,body,lines,bytes} (default pat: markdown headings)\n" ++
    "    Regex column extract-> xs:extract(col, pat, {keep?}?) (merges named (?<k>...) captures into rows; drops non-matches unless keep=true)\n" ++
    "  Query/shape helpers (lazy chains keep {rows,...} -- use .rows[1] or :first(), never xs[1]):\n" ++
    "    :top(k?, n?=15)->list{{key,count}} desc | :map(k)->list | :flat_map(k?)->list | " ++
    ":group_by(k)->map | :index_by(k, val?)->map | :contains(v)->bool | " ++
    ":slice(first, last?)->str (lines, not list; :sub for chars) | :split(sep?)->list | :join(sep?)->str | :or_else(fb|fn)\n" ++
    "  Sinks: :count(pred?)->num | :sum(k?)->num | :reduce(init, fn(acc,x,i))->acc | " ++
    ":first(pred?)->row? | :last(pred?)->row? | :min_by(k)->row? | :max_by(k)->row? | " ++
    ":any(pred?)->bool | :every(pred)->bool | :none(pred?)->bool\n" ++
    "  Pipes (0-hit safe no-op): :next() | :all(max_pages?=32) (raw pages only; prefer lazy :where/:agg/:count) | " ++
    ":read(opts?) | :edit(opts) | :rename(new, {dry?,max_files?,expect?})->edit | e:check()\n" ++
    "  More (:each/:partition/:compact/:reverse/:chunk/:zip/:stats/:entries/:enumerate/:pipe, keys/values/union) & string/regex recipes: help{load=\"data\"} & help{load=\"regex\"}.\n" ++
    "  1-Turn Anti-Bloat Discipline:\n" ++
    "    - Pick ONE grain per question -> return 1-2 keys, <=20-25 rows via :limit(N), NO raw dumps alongside aggregates.\n" ++
    "    - Filter relationally (`in_test=false`, `is_external=false`, `one_of=defs:pluck(\"name\")`, `resolved_path`) -- NEVER write 5+ item hardcoded blacklists.\n" ++
    "    - Before static-scraping computed runtime metrics/sizes (e.g. prompt KB), check `tools/`/`build.zig` in parallel in Turn 1 (or combine ORM + FP + s:re_gsub/re.unescape cleanly).\n" ++
    "  Patterns (0 loops): UNION ALL `local md=files{path=\"docs\",glob=\"*.md\"}; md:where{dir=\"docs/a\"}:extend{r=1}:union_all(md:where{mtime={within=\"7d\"}}:extend{r=2}):order_by{\"r\",\"-mtime\"}`; " ++
    "dirsql sections `files{path=\"docs\",glob=\"*.md\"}:sections():where{body={icontains={\"deprecated\",\"legacy\"}}}:top_per(\"path\",\"-lines\",2):select{\"path\",\"line\",\"header\",\"lines\"}`; " ++
    "extract+agg `grep{path=\"src\",kinds={\"comment\"},pattern=[=r[(?<tag>TODO|FIXME)]=r],extract=true}:where{in_test=false}:agg({\"tag\",\"dir\"},{n=\"count\",samples=\"collect_distinct(path,3)\"},\"-n\")`; " ++
    "decode strings via `s:re_gsub([=r[\\\\(.)]=r], map_or_fn)` or `re.unescape(s)` (never while char scanners); unpivot via `:first():entries()`.\n";
const RECIPE_READS =
    "- Parallel discover: return { a = read{path=\"f\"}, " ++
    "defs = symbols{path=\"src\", name={\"fn_a\",\"TypeA\"}, body=true}, " ++
    "callers = symbols{kind=\"callers\", name=\"fn_a\", path=\"src\", context=2}, " ++
    "tests = files{path=\"src\", glob=\"*_test.*\"}:select{\"path\",\"lines\"} }\n";
const RECIPE_QUERY =
    "- ORM query (1-turn unified ranking, zero blacklist): `local defs = symbols{kind=\"defs\", path=\"src/mod\"}:where{in_test=false, kind=\"fn\"}; " ++
    "return { top = symbols{kind=\"calls\"}:where{in_test=false, is_external=false, leaf={one_of=defs:pluck(\"name\")}}" ++
    ":agg({\"resolved_callee\",\"leaf\"}, {calls=\"count\", files=\"count_distinct(path)\", ext=\"count_if(!path:starts_with('src/mod/'))\"}, \"-calls\"):limit(20)" ++
    ":left_join(defs:agg(\"name\", {path=\"first(path)\", line=\"first(line)\"}), {on={leaf=\"name\"}, prefix=\"def_\"}) }`\n";
/// The recipes of a role that edits.
pub const DIRECT_PATTERNS_EDIT =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    RECIPE_QUERY ++
    "- Edit/insert (fresh lines/\"N#tag\" from read/symbols/grep; batch same-file edits in edits={}; insert via line+before|after): " ++
    "edit{path=p, edits={{line=\"a#tag\", replace=[=e[...]=e]}, " ++
    "{lines={\"b#tag\",\"c#tag\"}, replace=[=e[...]=e]}, " ++
    "{line=\"d#tag\", after=[=e[...]=e]}}}\n" ++
    DIRECT_SHAPE;

/// The recipes of a read-only role.
pub const DIRECT_PATTERNS_RO =
    "\n" ++
    "Recipes (1 call each):\n" ++
    RECIPE_READS ++
    RECIPE_QUERY ++
    "- Batch diff: return { hits = grep{pattern=\"sym\", path=\"src\"}, " ++
    "diff = git{staged=true, hunks=true} }\n" ++
    DIRECT_SHAPE;
pub const DIRECT_CORE_EDIT =
    "\n" ++
    "Core tools (scope: path?=\".\"|\"file\"|{\"a\",\"b\"}, glob?=\"*.zig,!*_test.zig\"; chain #ref:Collection methods instead of query params):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- edit: positional OR bulk (never mix) -> {ok,text,files_changed,edits_applied,changed_paths,by_file?,written}:\n" ++
    "  positional: edit{path, lines={a,b}|{\"a#tag\",\"b#tag\"}|line=N|\"N#tag\", replace|before|after, " ++
    "edits?, seen?, force?, dry?} (replace=\"\" deletes; \"\\n\" blank line; before|after take line= only; seen=true uses plain int lines).\n" ++
    "  bulk: edit{path?, glob?, qid?, find, with, regex?=false, kinds?, max_files?, expect?, dry?} ($1..$9/$$ captures, not %1; inline flags).\n" ++
    "- write{path, content} -> string receipt (not table); write{path, append=\"text\"}.\n" ++
    "- Filesystem ops (no shell; sandbox/policy; argv or named keys; help{load=\"fs\"}): " ++
    "mv|cp|mkdir|rm|chmod|ln|touch (e.g. mkdir{\"-p\",\"a/b\"}, chmod{mode=\"+x\",path=\"f\"}, " ++
    "ln{target=,link=,symbolic=true}; opts dir?, dry?, expect?) -> " ++
    "{ok,op,paths,count,dry,text,error?}.\n" ++
    "- Utilities & archives (no shell; flags/details: help{load=\"fs\"}):\n" ++
    "  du{\"-d\",1,\".\"} -> {ok,total_bytes,human,entries={{path,bytes,depth,is_dir,...}}," ++
    "count,truncated,text} | sha256{\"f\"...}|sha256{\"-c\",\"sums\"}|sha256{text=,check?} -> " ++
    "{ok,hash?,hashes?,entries,count,failed?,error?,text} |\n" ++
    "  which{\"zig\",...} -> {ok,found,path?,paths,entries,count,error?,text} | " ++
    "diff{\"-u\",\"a\",\"b\"}|diff{a_text=,b_text=} -> " ++
    "{ok,changed,equal,binary,added,removed,patch,text} |\n" ++
    "  tar{\"-tzf\"|\"-xf\"|\"-czf\",...} | unzip{\"-l\"|\"-d\",...} -> " ++
    "{ok,mode,gzip?,entries?={{path,kind,size,mode?,is_dir?}},count,total_bytes?,dry,text} " ++
    "(verdicts in ok/found/changed/failed without throwing; only usage/IO/policy throws).\n" ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} -> {ok,exit,text,stdout,stderr} " ++
    "(argv list; opts: dir, expect=\"any\"; string ops on .stdout; reports: help{load=\"git\"}).\n" ++
    RUN_LINE ++
    LUA_LINE;
pub const DIRECT_CORE_RO =
    "\n" ++
    "Core read tools (scope: path?=\".\"|\"file\"|{\"a\",\"b\"}, glob?=\"*.zig,!*_test.zig\"; chain #ref:Collection methods instead of query params):\n" ++
    READ_SHAPES ++
    GREP_LINE ++
    CORE_QUERY ++
    "- git{\"status\",\"-s\"} | git{args={...}, dir?} -> {ok,exit,text,stdout,stderr} " ++
    "(log/diff/show; opts: dir, expect=\"any\"; string ops on .stdout; reports: help{load=\"git\"}).\n" ++
    "- Read utilities (no shell; Zig stdlib; help{load=\"fs\"}): " ++
    "du{\"-d\",1,\".\"} | sha256{\"f\"} | which{\"zig\"} | " ++
    "diff{\"-u\",\"a\",\"b\"}|diff{a_text=,b_text=} | " ++
    "tar{\"-tzf\",\"a.tgz\"} | unzip{\"-l\",\"a.zip\"} " ++
    "(tar -x/-c & unzip extract are write-gated).\n" ++
    RUN_LINE ++
    LUA_LINE ++
    "\n" ++
    "Read-only role: edits, writes, and git writes are refused (including shell/io/os); report the needed change.";
pub const DIRECT_JIT =
    "\n" ++
    "More: stat{path}, disk_free{path?}, db{from=\"procs\"} (details: signature(\"name\")).\n" ++
    "On-demand help{} -> string: help{db=\"session\"|\"project\"|\"planner\"|\"ymir\"} | " ++
    "help{load=\"http\"} | " ++
    "help{topics=true} | help(\"word\") | signature(\"name\") | contract(\"name\"). " ++
    "Topics: db, db_session, db_project, db_planner, db_ymir, data, regex, expect, plan, waits, " ++
    "git, fs, lessons, workflow, http.";
pub const DIRECT_DELEGATE_MAIN =
    "\n" ++
    "Delegation (via workflows; start returns .run immediately; child end = mail):\n" ++
    "Discover: workflow.catalog{match?, tag?, tier?=\"project\"|\"user\"|\"bundled\"} -> {workflows,count,text} " ++
    "(bundled: " ++ BUNDLED_WORKFLOW_NAMES ++ "; help{load=\"workflow\"}).\n" ++
    "Run: workflow.start{name|path|code, args?} -> {run,text} (e.g. name=\"lane\", args={task=\"...\"}; lane=code+check+review, solo=code+check, tdd=red-green-review, issue_factory=issues->lane).\n" ++
    "Plan (<=8 steps): plan{title=\"...\", steps={...}} | plan{step=N, state=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\"} | " ++
    "plan{action=\"list\"|\"get\"|\"check\", id=N} (help{load=\"plan\"}).\n" ++
    "Ask: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}}}} -> str. Msg: msg{to, text} -> {resumed?,text}.\n" ++
    wait_forms("workflow.start");
pub const DIRECT_MAIN_RESTRICTED =
    "\n" ++
    "Coordination: ask_user{questions={{question=\"...\", options={\"A\",\"B\"}}}} -> string " ++
    "(signature(\"ask_user\")); local m = wait{mail=true, seconds?=30} -> {woke,text,why?}.";

pub const DIRECT_DELEGATE_ORCHESTRATOR =
    "\n" ++
    "Delegation: discover workflows via workflow.catalog{match?, tag?, " ++
    "tier?=\"project\"|\"user\"|\"bundled\"} and run via workflow.run{name|path|code, args?} " ++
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
