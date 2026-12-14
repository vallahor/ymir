//! Static codemode tool description prose, examples, and help/workflow guides.
//! Pure data with zero runtime dependencies.

const std = @import("std");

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
const HEAD_CALLS_PRE =
    "Bounded Lua 5.4 over Ymir bare globals. Native permissions and validation still apply; " ++
    "this is not a transaction and completed effects are not rolled back.\n" ++
    "Calls: call built-ins directly as bare globals (read{}, ";
const HEAD_CALLS_POST =
    "grep{}, query{}, lsp{}, git{}, pr{}, issue{}, run{}, http{}, help(), recipe, continue{}, " ++
    "mcp.<server>.<tool>{}). IMPORTANT: {structured=true} as a second arg returns " ++
    "tool-specific fields, not a universal wrapper. Read returns {path,first,last,total," ++
    "lines}; symbol/outline/region read returns {path,items={{name,first,last,path?}}} (no " ++
    "top-level lines/text). A wrong field is named with the valid fields. help(\"topic\"), " ++
    "signature(name), contract(name): live search over built-ins, connected " ++
    "mcp.<server>.<tool>{}, recipes, glossary, and rules.\n" ++
    "  tests{packages?, names?, seconds?} -> r; text(r.text) prints the counts, each failure " ++
    "with its code, leaks and cache notes. Fields (r.ok, r.passed, r.ran, r.cached, r.failed, " ++
    "r.failures, r.leaks, r.log) are for decisions in the script.\n" ++
    "  Call globals directly";
pub const HEAD_CALLS = HEAD_CALLS_PRE ++ "edit{}, write{}, " ++ HEAD_CALLS_POST;
pub const HEAD_CALLS_RO = HEAD_CALLS_PRE ++ HEAD_CALLS_POST;
/// Lean head up to the call-order clause (`PromptVariant.lean`).
const HEAD_CALLS_LEAN_PRE =
    "Bounded Lua 5.4 over Ymir bare globals (native permissions apply; completed effects are " ++
    "not rolled back).\n" ++
    "Calls: call built-ins as bare globals (read{}, ";
const HEAD_CALLS_LEAN_POST =
    "grep{}, query{}, lsp{}, git{}, pr{}, issue{}, run{}, http{}, help(), recipe, continue{}, " ++
    "mcp.<server>.<tool>{}). read{} and run{} return text-printable tables with fields " ++
    "(read: path,first,last,total,lines,text or items for symbol/outline/region; run: " ++
    "ok,exit,state,text,tail,ms,job). Wrong fields list valid ones. help(\"topic\"), " ++
    "signature(name), contract(name): live docs.\n" ++
    "  tests{packages?, names?, seconds?} -> r; text(r.text) prints counts/failures/leaks; " ++
    "fields (r.ok, r.passed, r.ran, r.cached, r.failed, r.failures, r.leaks, r.log) drive " ++
    "branching.\n" ++
    "  Call globals directly";
pub const HEAD_CALLS_LEAN = HEAD_CALLS_LEAN_PRE ++ "edit{}, write{}, " ++ HEAD_CALLS_LEAN_POST;
pub const HEAD_CALLS_RO_LEAN = HEAD_CALLS_LEAN_PRE ++ HEAD_CALLS_LEAN_POST;
/// The call-order clause of the head without the `order` piece.
pub const ORDER_FROM = "; independent calls already run in parallel, and a value is awaited " ++
    "only when the code uses it.";
/// The `order` piece: the explicit call order, in place of `ORDER_FROM`.
pub const ORDER = ". Script order: reads (query, read, grep, lsp, git, pr, issue, db) " ++
    "may start early; edits, run, checks, tests, http and MCP wait and stop after an error.";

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
    "IMPORTANT: local ok, report, items = check{paths?={...}} returns 3 values, not a " ++
    "table: emit report, not only ok. Keep failures, completeness flags and log paths. " ++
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
/// The same for read-only roles.
const WHEN_RO =
    "Rule: name the exact spot (path, lines, symbol, qid); the tool infers the rest.\n" ++
    "When -> tool (why):\n" ++
    WHEN_READS ++
    "  history of a line or symbol -> query{from=\"blame\"|\"symbol_history\"|\"git_churn\"}\n" ++
    "  verify a claim -> local ok, report = check{paths={p}}, or tests{names={...}}\n";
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
    "plans, steps, criteria, entries, lessons, settings), SQLite (db=). Pipe/page: " ++
    "continue=r.qid, from=r.qid, to=\"...\", paths=r.qid, recall=r.qid; contract(\"query\")";
pub const HEAD_FAILURES =
    HEAD_FAILURES_TOP ++ WHEN_RW ++ FILES_READ ++ FILES_WRITE ++ QUERY_LINE;
pub const HEAD_FAILURES_RO = HEAD_FAILURES_TOP ++ WHEN_RO ++ FILES_READ ++ ".\n" ++ QUERY_LINE;
/// Lean failures, intent table, files, and hot query tables (`PromptVariant.lean`).
const HEAD_FAILURES_LEAN_TOP =
    "\n" ++
    "Failures: syntax errors run no code; pcall catches errors, not effects; catch " ++
    "read-only misses with pcall. Unchecked run{} failures stop before the next effect " ++
    "(check r.ok/r.exit/r.state or pass expect=\"any\"). check{}/tests{} return failures " ++
    "without raising: inspect before acting.\n" ++
    "CRITICAL: never replay writes that already ran. MUST: patch a stopped script with " ++
    "resume{run=\"rN\", ...}; resume a paused wait with continue{run=\"rN\"} alone.\n" ++
    "Output: text()/print()/return prints; a silent script echoes the last call. " ++
    "local ok, report, items = check{paths?={...}} returns 3 values: emit report, not only ok. " ++
    "Keep failures/logs; never repeat effects for output.\n\n";
const WHEN_LEAN_READS =
    "  known files -> read{paths={...}} whole in one script (400 lines/file; read{path} 800)\n" ++
    "  known symbol -> read{path, symbol=\"name\"|symbols={...}} or " ++
    "query{from=\"symbols\"|\"refs\"|\"callers\"}\n" ++
    "  text search -> grep{pattern, body=true} (hits + whole definitions)\n";
const WHEN_LEAN_RW =
    "When -> tool:\n" ++
    WHEN_LEAN_READS ++
    "  edit read lines -> edit{path, lines={a,b}, replace=...} | line=N, before|after=... | " ++
    "edits={{lines={a,b}, replace=...}, ...}\n" ++
    "  multi-file edit -> edit{glob|paths|qid, steps={...}, expect=N}; write{path, content}\n" ++
    "  git / GitHub -> git{} / git.<verb>{} (add, commit, push, status, diff, log, ...), " ++
    "pr{}, issue{} (not git/gh in run{})\n" ++
    "  verify -> check{paths={p}} while editing; narrow tests{} once at end (skip docs/copy)\n" ++
    "  stopped script -> resume{run=\"rN\", ...} (applied writes stay applied)\n";
const WHEN_LEAN_RO =
    "When -> tool:\n" ++
    WHEN_LEAN_READS ++
    "  git / history -> git{} / git.<verb>{}, query{from=\"blame\"|\"commits\"} " ++
    "(not git in run{})\n" ++
    "  verify -> local ok, report = check{paths={p}}; tests{names={...}}\n";
const FILES_LEAN_READ =
    "  Files: MUST: batch every read the next step needs in one script; use lines={a,b} " ++
    "only past 800 lines. read{path, lines?, whole?, json?, jsonl?, tail?, match?, region?, " ++
    "symbol?, symbols?, outline?, paths?, qid?}; unchanged re-reads return only new lines";
const FILES_LEAN_WRITE =
    ". MUST: after reading, edit by position (inclusive lines from read{}; validated before " ++
    "write). edits={...} applies disjoint ranges bottom-up (highest lines first, same " ++
    "snapshot). write{}, formatters (zig fmt), and file-modifying run{} invalidate prior " ++
    "read{} snapshots: re-read (read{path, lines={a,b}}) before edit{}, or pass " ++
    "seen=\"lint\"|true (e.g. edit{path=p, lines={a,b}, replace=..., seen=true}) for fresh " ++
    "check/lint/diff lines (current disk lines, no remap). After edit/check without " ++
    "re-reading, only lines before earlier edits keep original numbers; re-read " ++
    "changed/later lines or pass seen=\"check\"|true. Never guess unread lines.\n";
const QUERY_LEAN =
    "  Query: query{from=..., path?, paths?, glob?, where?, select?, agg?, group?, order?, " ++
    "limit?} -> {rows,count,more,qid,text}. Filter ops: where={col=val|{ne|contains|like|" ++
    "prefix|suffix|gt|gte|lt|lte|one_of|[\"in\"]|not_in|between|null|[\"not\"]=...}}. " ++
    "Tables: files (kind=\"dir\", depth=1), symbols, refs, callers, commits, blame; " ++
    "Ymir: sessions, runs, events, messages, mail, plans, steps, backlog, decisions (of=); " ++
    "SQLite: db=\"session\"|\"project\"|\"ymir\"|\"<file.db>\" (from=\"sqlite_master\" lists " ++
    "tables). " ++
    "Pipe/page: from|paths|continue=r.qid; help(\"query\") / contract(\"query\")";
pub const HEAD_FAILURES_LEAN =
    HEAD_FAILURES_LEAN_TOP ++ WHEN_LEAN_RW ++ FILES_LEAN_READ ++ FILES_LEAN_WRITE ++ QUERY_LEAN;
pub const HEAD_FAILURES_RO_LEAN =
    HEAD_FAILURES_LEAN_TOP ++ WHEN_LEAN_RO ++ FILES_LEAN_READ ++ ".\n" ++ QUERY_LEAN;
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
    "git{staged=true,hunks=true}); 25 typed verbs " ++
    "git.status|diff|log|show|blame|branches|tags|stashes|add|commit|switch|branch|tag|stash|" ++
    "merge|rebase|cherry_pick|restore|reset|fetch|pull|push|rev_parse|rm|mv -> " ++
    "{ok,exit,action,sha?,branch?,changed?,conflicts?,text} (signature(\"git\")). " ++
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
    "edit{path=p,lines={a,b},replace=\"...\"}; local ok,r=check{paths={p}}; text(r)\n" ++
    "Edit and check: local p=\"src/a.c\"; " ++
    "edit{path=p,edits={{lines={10,30},replace=\"...\"}," ++
    "{line=50,after=\"...\"}}}; local ok,report=check{paths={p}}; text(report); " ++
    "if not ok then return end; text(run{cmd=\"<test>\"})\n" ++
    "Multi-file edit+check: edit{path=\"src/a.c\",lines={1,5},replace=\"...\"}; " ++
    "edit{path=\"src/b.c\",line=10,after=\"...\"}; " ++
    "local ok,report=check{paths={\"src/a.c\",\"src/b.c\"}}; text(report)\n";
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
    "sqlite3 -> db{name=\"session\"|\"project\"|\"ymir\",schema=true|sql=...} or " ++
    "query{db=\"F\",from=\"sqlite_master\"|\"...\"}; " ++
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
    "list of like tables prints as a TOON table. .. joins numbers and booleans directly: " ++
    "write \"ok=\" .. ok, never tostring(x). Outside pcall a nil in .. gives [err#N] and a " ++
    "note.\n" ++
    "  Strings: long brackets [=[a\\.b]=] (or [==[...]==]); fmt(\"%s %d %v\", ...); " ++
    "s:trim(); string.replace(s, old, new) -> text, count; re.* takes regex (RE2-like, " ++
    "no lookaround/backrefs); string.* takes Lua patterns; text_result works with ..\n" ++
    "  Lines: lines(path) iterates a file: for l, n in lines(\"run.log\") do; s:lines() or " ++
    "string.lines(s) iterates a string, 1 value per line.\n" ++
    "  Data: json.encode/decode, pick(r, fields, max?), store(key, v)/load(key) keep " ++
    "values across scripts, outcome() describes the last finished call.\n" ++
    "  Syntax: ipairs/pairs, #t, local a,b=f(); field inside call: text(f(x).text). No " ++
    "io/os/require/setmetatable.\n";
const HELPERS_RW =
    "Helpers (\"-> a, b\": multi-return): query, grep, read, edit, write, run, git, pr, " ++
    "issue, http, help, recipe, continue, resume, lsp, pick, lines(path), stat, disk, " ++
    "disk_free, remove{caches?={\".zig-cache\",\"zig-out\"}, dir?} " ++
    "(build cache folders only, never other files), " ++
    "check, claim (parallel lanes only), search, stacks, wait_for, procs, changes, " ++
    "me(), parent(), siblings(), db, transcript{id, last?, grep?}.";
const HELPERS_RO =
    "Helpers (\"-> a, b\": multi-return): query, grep, read, run, git, pr, " ++
    "issue, http, help, recipe, continue, resume, lsp, pick, lines(path), stat, disk, " ++
    "disk_free, check, search, stacks, wait_for, procs, changes, " ++
    "me(), parent(), siblings(), db, transcript{id, last?, grep?}.";
pub const HEAD_SEARCH =
    SEARCH_PRE ++ "read/edit" ++ SEARCH_POST ++ COMBOS_WRITE_1 ++ COMBOS_MID ++
    COMBOS_WRITE_2 ++ SHELL_AND_LUA_PRE ++ BULK_LINE ++ LUA_BLOCK ++ HELPERS_RW;
pub const HEAD_SEARCH_RO =
    SEARCH_PRE ++ "read" ++ SEARCH_POST ++ COMBOS_MID ++
    SHELL_AND_LUA_PRE ++ LUA_BLOCK ++ HELPERS_RO;
/// Lean search, forge, run/Lua note, and 3 high-value combos (`PromptVariant.lean`).
const SEARCH_LEAN_PRE =
    "  Search & Forge: grep{pattern?|patterns?, path?, glob?, ext?, regex?, literal?, " ++
    "count?, limit?, depth?, context?, expand?, body?} -> {rows,paths,qid,total,text} " ++
    "(pipes to ";
const SEARCH_LEAN_POST =
    " via paths=r.qid; context/expand/body return text, no qid). " ++
    "git{rev?, base?, range?, staged?, hunks?, paths?, log?, show?} / " ++
    "git.<verb>{dir?, ...} (status, diff, log, show, add, commit, push, pull, fetch, " ++
    "switch, branch, stash, restore, reset; git.log{limit=N}), pr.<verb>{}, " ++
    "issue.<verb>{} (signature(\"git\"|\"pr\"|\"issue\")); " ++
    "db{name=\"session\"|\"project\"|\"ymir\", " ++
    "schema=true|sql=...} (raw SQLite; call schema=true before writing SQL, never guess " ++
    "table/column names; prefer query{} for Ymir state); " ++
    "lessons{}; lesson{}; skill{load|select|drop|deselect=\"name\"}.\n" ++
    "  Run & Lua: run{cmd=..., argv?, timeout?, background?, job?, wait=N} -> " ++
    "{ok,exit,state,text,tail,ms,job} stays ONLY for builds, tests, and project scripts; " ++
    "MUST: use codemode built-ins and Lua 5.4 instead of shelling out in run{} " ++
    "(read{}/grep{}/query{}/edit{}/git{}/git.<verb>{}/pr{}/issue{}, never " ++
    "cat/sed/rg/find/ls/jq/git/gh or inline python/node/ruby/perl, blocked). " ++
    "http{...}; mcp.<server>.<tool>{...}; resume{run?=\"rN\", edit?, " ++
    "lines?|line?, replace?}. " ++
    "Lua: .. joins numbers/booleans directly (never tostring(x); nil in .. gives [err#N]); " ++
    "[=[...]=], fmt(\"%s %d %v\", ...), re.* (RE2), string.* (Lua patterns), " ++
    "text_result works with .., " ++
    "lines(path), s:lines(), json.encode/decode, pick(), store()/load(); no io/os/require; " ++
    "help(\"topic\") for more.\n\n" ++
    "Combos:\n";
const COMBOS_LEAN_RW =
    "Batch read + edit + check: text(read{paths={\"src/a.c\",\"src/b.c\"}}); " ++
    "edit{path=\"src/a.c\",lines={10,14},replace=\"...\"}; " ++
    "local ok,report=check{paths={\"src/a.c\"}}; text(report)\n" ++
    "Grep->read: local g=grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
    "text(read{paths=g.qid})\n" ++
    "Multi-file refactor: text(edit{glob=\"src/**/*.c\",steps={{find=[=[\\bold\\b]=]," ++
    "with=\"new\",regex=true,kinds={\"code\"}}},expect=3})";
const COMBOS_LEAN_RO =
    "Batch read: text(read{paths={\"src/a.c\",\"src/b.c\"}})\n" ++
    "Grep->read: local g=grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
    "text(read{paths=g.qid})\n" ++
    "Pipeline: local s=query{from=\"symbols\",path=\"src\",where={name=\"send\"}}; " ++
    "text(query{from=s.qid,to=\"callers\",callee=\"send\"})";
pub const HEAD_SEARCH_LEAN =
    SEARCH_LEAN_PRE ++ "read/edit" ++ SEARCH_LEAN_POST ++ COMBOS_LEAN_RW;
pub const HEAD_SEARCH_RO_LEAN =
    SEARCH_LEAN_PRE ++ "read" ++ SEARCH_LEAN_POST ++ COMBOS_LEAN_RO;
/// The head with every optional line and the parallel-calls clause.
pub const DESC_HEAD =
    HEAD_CALLS ++ ORDER_FROM ++ HEAD_FAILURES ++ SCOUT_CLONE_HANDOFF ++ ".\n" ++ LSP_LINE ++
    TS_LINE ++ HEAD_SEARCH;

/// Delegation block shared prefix for main and orchestrators.
const DELEGATE_TOP =
    "\nIsolate edits in subagent.code{} (managed worktree; no manual git worktree add).\n" ++
    "GitHub auto-hydration: subagent.fix{issue=\"#N\"}, subagent.fix{pr=\"#N\"}, or " ++
    "subagent.code{fix=\"#N\"} auto-hydrate issue/PR details, checks, comments.\n" ++
    "Review: subagent.review{of=\"<finished_child_id>\", task=...} (finished child id, " ++
    "never self).\n" ++
    "Handoff: pass query={{clone=r.qid}} OR name target paths in task (no query/query_skip " ++
    "needed; query_skip=\"<why>\" ONLY without checkout source). ";
/// Main session delegation block (async `workflow.start{}`).
pub const DELEGATE =
    DELEGATE_TOP ++
    "Multi-step/fan-out: workflow.start{name=\"<saved-or-native>\", args={...}} or " ++
    "workflow.start{code=[=[...]=], args={...}}.\n" ++
    "CRITICAL: never poll subagents; their ends arrive as pushed mail. Wait only when " ++
    "blocked or asked.";
/// Orchestrator delegation block (`workflow.run{}`).
pub const DELEGATE_ORCHESTRATOR =
    DELEGATE_TOP ++
    "Multi-step/fan-out: workflow.run{name=\"<saved-or-native>\", args={...}} or " ++
    "workflow.run{code=[=[...]=], args={...}}.\n" ++
    "CRITICAL: never poll subagents; their ends arrive as pushed mail. Wait only when " ++
    "blocked or asked.";
/// Tail for main sessions (never `done{}`, never `msg{to?=parent}`, never `workflow.run`).
pub const TAIL =
    "\n" ++
    "Coordination (implicit run/plan/step): plan{step=N,state=?,brief=?}; plan{}. " ++
    "subagent.code|fix|investigate|design|docs|review{of=}|eval{of=}|summarize{of=}|" ++
    "specialist{name=} -> {run,role,text} (inline=true: checklist+schema); " ++
    "subagent.list|status{id}|msg|cancel{id}|wait{ids}|handoff{id}|cleanup.\n" ++
    "workflow.start|resume|patch; inline=true stages MUST end with " ++
    "deliver{status=\"pass\", summary=\"...\"} (verb optional when 1 stage is open; " ++
    "host fills checks, git, not_checked; signature(\"workflow\")).\n" ++
    "msg{to=\"<child_id>\",text,call?,reply?,urgent?} (ended child: resumes); wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; agent.orchestrator{goal,accept},
    ++ " agent.oracle{question,handoff}, agent.summarize{of}, agent.status{}, " ++
    "decisions, ask_user; checkpoint/rewind act after script.";
/// Tail for main sessions without subagent delegation in their catalog.
pub const MAIN_RESTRICTED_TAIL =
    "\n" ++
    "Coordination (implicit run/plan/step): plan{step=N,state=?,brief=?}; plan{}. " ++
    "wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; decisions, ask_user;
    ++ " checkpoint/rewind act after script.";
/// Tail for orchestrator sessions (`workflow.run`, `msg{to?=parent}`, `done{}` once; no `deliver`).
pub const ORCHESTRATOR_TAIL =
    "\n" ++
    "Coordination (implicit run/plan/step/parent): plan{step=N,state=?,brief=?}; plan{}. " ++
    "subagent.code|fix|investigate|design|docs|review{of=}|eval{of=}|summarize{of=}|" ++
    "specialist{name=} -> {run,role,text}; " ++
    "subagent.list|status{id}|msg|cancel{id}|wait{ids}|handoff{id}|cleanup.\n" ++
    "workflow.run|resume|patch (signature(\"workflow\")).\n" ++
    "MUST end work with done{status=\"pass\", summary=\"...\"} (or \"issues\"|\"blocked\"; " ++
    "host fills checks, red_green, git, not_checked).\n" ++
    "msg{to?=parent,text,call?,reply?,urgent?} (ended child: resumes); wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; agent.oracle{question,handoff},
    ++ " agent.summarize{of}, agent.status{}, decisions, ask_user; " ++
    "checkpoint/rewind act after script.";
/// The single `done{}` clause included in subagent descriptions when `options.report == true`.
pub const REPORT_HELPER =
    "MUST end work with done{status=\"pass\", summary=\"...\"} " ++
    "(or \"issues\"|\"blocked\"; host fills checks, red_green, git, not_checked).";
/// Tail for subagents when `options.report == true` (`done{}` appears once).
pub const SUBAGENT_TAIL_REPORT =
    "\n" ++
    "Coordination (implicit run/plan/step/parent): plan{step=N,state=?,brief=?}; plan{}. " ++
    REPORT_HELPER ++ " " ++
    "msg{to?=parent,text,call?,reply?,urgent?}; wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; decisions, ask_user;
    ++ " checkpoint/rewind act after script.";
/// Tail for subagents when `options.report == false`.
pub const SUBAGENT_TAIL =
    "\n" ++
    "Coordination (implicit run/plan/step/parent): plan{step=N,state=?,brief=?}; plan{}. " ++
    "msg{to?=parent,text,call?,reply?,urgent?}; wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; decisions, ask_user;
    ++ " checkpoint/rewind act after script.";
/// Tail for read-only oracle sessions (never `done{}`, never write tools).
pub const ORACLE_TAIL =
    "\n" ++
    "Coordination (implicit run/plan/step/parent): " ++
    "msg{to?=parent,text,call?,reply?,urgent?}; wait{mail=true}. " ++
    \\Reads: query{from="steps"|"runs"|"mail"|...}; decisions, ask_user.
    ;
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

pub const REVERT = "Undo: local e=edit({...},{structured=true}) ... e:revert(); or local " ++
    "m=mark{paths?={...}} ... revert(m) (every change since the mark, in reverse order). " ++
    "Hash-checked: a file changed by someone else is a conflict; created files are removed; " ++
    "no git needed. A restore after a failure: revert{m, always=true}.";
pub const EXPECT_LEAN =
    "Outcomes: expect=\"ok\"|\"fail\"|\"any\" and always=true control error stops " ++
    "(help(\"expect\")).";
pub const REVERT_LEAN =
    "Undo: e:revert() or local m=mark{} ... revert(m) / revert{m, always=true} " ++
    "(help(\"revert\")).";

pub const TPL = "One call: verify, and in the same script read the failing lines if it fails: " ++
    "local r=tests{...}; if not r.ok then <read the failure ranges with lines={a,b}> end";

pub const DATA_POINTER = "\nAs data (fields, required ones, return modes): contract(\"{s}\").";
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
    .{ "check", "local ok, report = check{paths={\"src/main.zig\"}}; text(report)" },
    .{ "tests", "local r = tests{names={\"my_test\"}}; text(r.text)" },
    .{ "steps", "text(steps{{name=\"check\", command=\"zig build check\"}})" },
    .{ "lsp", "text(lsp{action=\"references\", path=\"src/main.zig\", symbol=\"main\"})" },
    .{ "pr", "text(pr.list{state=\"open\"})" },
    .{ "issue", "text(issue.list{state=\"open\"})" },
    .{ "http", "local r = http{url=\"https://api.example.com/status\"}; text(r.text)" },
    .{ "help", "text(help(\"git\"))" },
    .{ "recipe", "text(recipe.list{})" },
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
    .{ "db", "text(db{name=\"app.db\", sql=\"SELECT * FROM items LIMIT 10\"})" },
    .{ "plan", "text(plan{step=1, state=\"done\", brief=\"verified\"})" },
    .{
        "done",
        "done{status=\"pass\", summary=\"verified\", checks={{cmd=\"zig build check\", exit=0}}}",
    },
    .{ "msg", "msg{text=\"ready for review\"}" },
    .{ "skill", "skill{load=\"zig-lang\"}" },
    .{
        "subagent",
        "local s = subagent.code{task=\"fix foo\", accept={\"zig build check\"}, " ++
            "query_skip=\"scoped\"}; text(s.text)",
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
    "integrate, summarize; subagent.start{..., kind?} also supported), wait{runs?}, " ++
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
    "\nInline: with inline=true, or `--- inline=true` as the first line, each " ++
    "subagent.<verb> or subagent.start is a stage brief that you run; " ++
    "deliver{verb=KIND, status, summary, result} ends it and returns the next one." ++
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

/// Direct variant (`PromptVariant.direct`): compact intro, fill-in-the-blank turn-saving
/// recipes, Core 7 signatures, 1-line JIT discovery pointer, and compact role tails.
pub const DIRECT_INTRO =
    "Bounded Lua 5.4 over bare Ymir globals (no io/os/require; use text()/print()/return to " ++
    "emit output).\n" ++
    "Reads parallelize automatically; effects run in order, stop on error, and are not " ++
    "rolled back. Minimize turns: 1 call for a known edit, <=2 calls for multi-file work.";

pub const DIRECT_PATTERNS_EDIT =
    "\nRecipes (fill in and run in 1 call):\n" ++
    "- Locate+Read (never guess paths): local g = grep{pattern=\"sym\", path=\"src\"}; " ++
    "text(read{paths=g.qid}) -- or query{from=\"files\", where={path={contains=\"name\"}}}.\n" ++
    "- Known-file Read+Edit: local r = read{path=p}; edit{path=p, lines={a,b}, " ++
    "replace=\"...\"}; -- or edits={{lines={a,b}, replace=\"...\"}, ...}.\n" ++
    "- Confident Edit+Verify (lines already in context, or fresh from check{}/lint/compiler " ++
    "error -> pass seen=true, do not re-read): edit{path=p, lines={a,b}, replace=\"...\", " ++
    "seen=true}; local ok, rep = check{paths={p}}; text(rep) -- skip check{} on docs/copy.\n" ++
    "- Multi-file Replace+Test: edit{glob=\"src/**/*.zig\", steps={{find=\"old\", " ++
    "with=\"new\"}}, expect=N}; local r = run{cmd=\"...\", expect=\"any\"}; text(r.tail).\n" ++
    "- Recover stopped script without replaying writes: resume{run=\"rN\", ...}.";

pub const DIRECT_PATTERNS_RO =
    "\nRecipes (fill in and run in 1 call):\n" ++
    "- Locate+Read (never guess paths): local g = grep{pattern=\"sym\", path=\"src\"}; " ++
    "text(read{paths=g.qid}) -- or query{from=\"files\", where={path={contains=\"name\"}}}.\n" ++
    "- Batch Read+Filter: local r = read{paths={\"a.zig\",\"b.zig\"}}; filter in Lua and " ++
    "emit concise text().\n" ++
    "- Recover a stopped read script: resume{run=\"rN\"}.";

pub const DIRECT_CORE_EDIT =
    "\nCore 7:\n" ++
    "- read{path|paths|qid, lines?={a,b}, symbol?|symbols?, outline?} -> " ++
    "{path,first,last,total,lines,text|items}\n" ++
    "- grep{pattern|patterns, path?, glob?, regex?, context?, body?} -> " ++
    "{rows,paths,qid,total,text}\n" ++
    "- query{from=\"files\"|\"symbols\"|\"refs\"|\"callers\"|\"commits\", path?, where?, " ++
    "limit?} -> {rows,count,qid,text} (files column is path, not name)\n" ++
    "- edit (2 separate modes, never mix lines/line with steps/find/with): " ++
    "positional edit{path, lines={a,b}|line=N, replace|before|after, edits?, seen?} OR " ++
    "replace edit{path|glob|paths|qid, steps={{find,with,regex?}}, expect=N}\n" ++
    "- write{path, content}\n" ++
    "- git.<verb>{dir?, ...} (status, diff, log, show, add, commit, push, branch, switch, " ++
    "restore, reset)\n" ++
    "- local ok, rep, items = check{paths?={...}}\n" ++
    "- local r = run{cmd, timeout?, expect?=\"any\"} -> {ok,exit,text,tail,ms} " ++
    "(builds/tests only; Lua uses .. and [=[...]=])";

pub const DIRECT_CORE_RO =
    "\nCore read tools:\n" ++
    "- read{path|paths|qid, lines?={a,b}, symbol?|symbols?, outline?} -> " ++
    "{path,first,last,total,lines,text|items}\n" ++
    "- grep{pattern|patterns, path?, glob?, regex?, context?, body?} -> " ++
    "{rows,paths,qid,total,text}\n" ++
    "- query{from=\"files\"|\"symbols\"|\"refs\"|\"callers\"|\"commits\", path?, where?, " ++
    "limit?} -> {rows,count,qid,text} (files column is path, not name)\n" ++
    "- git.<verb>{dir?, ...} (status, diff, log, show, branch)\n" ++
    "- local ok, rep, items = check{paths?={...}}\n" ++
    "- local r = run{cmd, timeout?, expect?=\"any\"} -> {ok,exit,text,tail,ms} " ++
    "(builds/tests only; Lua uses .. and [=[...]=])";

pub const DIRECT_JIT =
    "\nMore: help(\"topic\") and signature(\"name\") cover advanced helpers (tests, http, mcp, " ++
    "expect, db, lessons).";

pub const DIRECT_DELEGATE_MAIN =
    "\nDelegation: subagent.code|fix|investigate|design|docs|review{of=}|eval{of=} " ++
    "(managed worktree; pass query={{clone=r.qid}} or name target paths in task).\n" ++
    "Multi-step/fan-out: workflow.start{name|code, args?}. Ask user only on costly " ++
    "ambiguity: ask_user{question=\"...\"}.\n" ++
    "Never poll children (completions arrive as pushed mail); msg{to, text}; wait{mail=true}.";

pub const DIRECT_MAIN_RESTRICTED =
    "\nCoordination: ask_user{question=\"...\"}; wait{mail=true}.";

pub const DIRECT_DELEGATE_ORCHESTRATOR =
    "\nDelegation: run children via workflow.run{name|code, args?} using subagent.<verb>{} " ++
    "(pass query={{clone=r.qid}} or name paths in task; reviews go to subagent.review{of=}).\n" ++
    "Never poll children (completions arrive as pushed mail); msg{to?=parent, text}; " ++
    "wait{mail=true}.\n" ++
    "End work with done{status=\"pass\"|\"issues\"|\"blocked\", summary=\"...\"} (host fills " ++
    "checks, red_green, git, not_checked).";

pub const DIRECT_SUBAGENT_REPORT =
    "\nCoordination: msg{to?=parent, text}; wait{mail=true}.\n" ++
    "End work with done{status=\"pass\"|\"issues\"|\"blocked\", summary=\"...\"} (host fills " ++
    "checks, red_green, git, not_checked).";

pub const DIRECT_SUBAGENT =
    "\nCoordination: msg{to?=parent, text}; wait{mail=true}.";

pub const DIRECT_ORACLE =
    "\nCoordination: msg{to?=parent, text}; wait{mail=true}.";
