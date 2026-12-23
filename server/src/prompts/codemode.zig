//! Static codemode tool description prose, examples, and help/workflow guides.
//! Pure data. Bundled Tier-3 `.zon` workflow names come from `workflow/bundled.zig`.

const std = @import("std");
const texts = @import("texts.zig");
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

/// Concise copy-ready `done{}` examples for agents that must finish with `done{}`
/// (full rules: signature("done")).
pub fn done_guidance(profile: DoneProfile) []const u8 {
    return texts.get(.codemode, switch (profile) {
        .generic => .done_generic,
        .orchestrator => .done_orchestrator,
        .task => |kind| switch (kind) {
            .code, .integrate, .docs => .done_code,
            .fix => .done_fix,
            .review => .done_review,
            .investigate => .done_investigate,
            .design => .done_design,
            .eval => .done_eval,
            .summarize => .done_summarize,
        },
    });
}

/// The end of bash's description while the preference is on, after a space: the choice is made
/// where bash is picked.
pub const BASH_PREFERENCE = texts.embedded(.tools, .bash_preference);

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
pub const TS_LINE = texts.embedded(.codemode, .ts_line);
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
pub const PROJECT_HEAD = texts.embedded(.codemode, .project_head);

pub const DATA_POINTER = texts.embedded(.codemode, .data_pointer);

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

/// The form of one `steps` item of plan{}. The plan refusal gives the same text
/// (`STEP_FORM` in runner/coordination.zig): keep the 2 texts equal.
pub const PLAN_STEP_FORM = "A step is a string or {title=\"...\" (required), " ++
    "summary?=\"...\", accept?={\"criterion\", ...} (a list), needs?={1}, uses?={1}, " ++
    "who?=\"...\"}.";
/// A copy-paste call of the tools models call most, by bare name. In a run of an agent
/// session signature(NAME) shows it on its `Example:` line, contract(NAME) as its `example`
/// field and line; a run without a session keeps the recorded texts.
pub const EXAMPLES: std.StaticStringMap([]const u8) = .initComptime(examples: {
    @setEvalBranchQuota(100_000);
    const keys = std.enums.values(texts.Key(.examples));
    var out: [keys.len]struct { []const u8, []const u8 } = undefined;
    for (keys, &out) |key, *row| row.* = .{ @tagName(key), texts.embedded(.examples, key) };
    break :examples out;
});

/// The example call of `tool` in this session; null: it has none.
pub fn example(tool: []const u8) ?[]const u8 {
    const key = std.meta.stringToEnum(texts.Key(.examples), tool) orelse return null;
    return texts.get(.examples, key);
}
pub const WORKFLOW_GUIDE = texts.embedded(.codemode, .workflow_guide);

/// Core-tool signature lines injected dynamically when the project has checkers / test runners.
pub const CHECK_TOOL_LINE = texts.embedded(.codemode, .check_line);
pub const TESTS_TOOL_LINE = texts.embedded(.codemode, .tests_line);
pub const VERIFY_RECIPE_BOTH = texts.embedded(.codemode, .verify_both);
pub const VERIFY_RECIPE_CHECK = texts.embedded(.codemode, .verify_check);
pub const VERIFY_RECIPE_TESTS = texts.embedded(.codemode, .verify_tests);
/// Crisp mental-model header: Flow, Rules & Traps, Errors, and Closed-World rules.
pub const DIRECT_INTRO = texts.embedded(.codemode, .intro);

/// Adjacent query tools + Collection reference shared by all roles.
pub const DIRECT_QUERY = texts.embedded(.codemode, .query);

/// The recipes of a role that edits.
pub const DIRECT_PATTERNS_EDIT = texts.embedded(.codemode, .patterns_edit);

/// The recipes of a read-only role.
pub const DIRECT_PATTERNS_RO = texts.embedded(.codemode, .patterns_read);

pub const DIRECT_CORE_EDIT = texts.embedded(.codemode, .core_edit);

pub const DIRECT_CORE_RO = texts.embedded(.codemode, .core_read);

pub const DIRECT_JIT = texts.embedded(.codemode, .on_demand);

pub const DIRECT_DELEGATE_MAIN = texts.embedded(.codemode, .main);

pub const DIRECT_MAIN_RESTRICTED = texts.embedded(.codemode, .main_restricted);

pub const DIRECT_DELEGATE_ORCHESTRATOR = texts.embedded(.codemode, .orchestrator);

/// The tail of a subagent or an oracle: only the calls that report back to its caller.
pub const DIRECT_SUBAGENT = texts.embedded(.codemode, .subagent);
pub const DIRECT_SUBAGENT_REPORT = texts.embedded(.codemode, .subagent_report);
pub const DIRECT_ORACLE = texts.embedded(.codemode, .oracle);
