//! Discovery data is independent of the argument checks in helpers.SPECS.
//! Text and argument order follow src/cm_lib/help.odin in the codemode reference.
const std = @import("std");

pub const SIGNATURES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "plan", "plan{step:integer, state?, brief?} -> {text}: changes a step (the host " ++
        "closes a step from the child's typed done{} result). plan{} -> {text}: shows it. " ++
        "plan=ID: another plan. Several steps: workflow.start{} (main) or workflow.run{} " ++
        "(orchestrator)." },
    .{ "subagent", "subagent.code{} | .fix{} | .investigate{} | .design{} | .docs{} | " ++
        ".review{of=} | .eval{of=} | .summarize{of=, since?} | .specialist{name=} -> " ++
        "{run:string, role:string, text}: starts a " ++
        "subagent with role derived from the verb " ++
        "(inline=true returns the stage checklist and pass schema without starting; " ++
        "request=N puts backlog request row N in the lane, and the lane's merge closes it). " ++
        "Management: subagent.list{}, .status{id?, activity?, brief?, minutes?}, " ++
        ".msg{}, .cancel{id}, .wait{ids}, .handoff{id, model?|effort?|limit?|give?|restart?}, " ++
        ".cleanup{ids?|filters?, dry?, expect?, discard?}." },
    .{ "subagent.code", "subagent.code{task?:string, accept?:string[], fix?:string, " ++
        "issue?:string, pr?:string, query?:table | query_skip?:string, name?:string, " ++
        "model?:string, effort?:string, inline?:boolean, worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:string} -> " ++
        "{run:string, role:string, text}: starts a code subagent." },
    .{ "subagent.fix", "subagent.fix{task?:string, accept?:string[], issue?:string, " ++
        "pr?:string, fix?:string, query?:table | query_skip?:string, name?:string, " ++
        "model?:string, effort?:string, inline?:boolean, worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:string} -> " ++
        "{run:string, role:string, text}: starts a fix subagent." },
    .{ "subagent.investigate", "subagent.investigate{task?:string, issue?:string, pr?:string, " ++
        "fix?:string, query?:table | query_skip?:string, name?:string, model?:string, " ++
        "effort?:string, inline?:boolean, worktree?:boolean, lessons?:boolean, step?:integer, " ++
        "plan?:integer, brief?:string, group?:string, policy?:table, metadata?:table, " ++
        "request?:integer, strategy?:string} -> {run:string, role:string, text}: starts an " ++
        "investigate subagent." },
    .{ "subagent.design", "subagent.design{task:string, query?:table | query_skip?:string, " ++
        "name?:string, model?:string, effort?:string, inline?:boolean, worktree?:boolean, " ++
        "lessons?:boolean, step?:integer, plan?:integer, brief?:string, group?:string, " ++
        "policy?:table, metadata?:table, request?:integer, strategy?:string} -> " ++
        "{run:string, role:string, text}: starts a design subagent." },
    .{ "subagent.docs", "subagent.docs{task:string, accept:string[], query?:table | " ++
        "query_skip?:string, name?:string, model?:string, effort?:string, inline?:boolean, " ++
        "worktree?:boolean, lessons?:boolean, step?:integer, plan?:integer, brief?:string, " ++
        "group?:string, policy?:table, metadata?:table, request?:integer, strategy?:string} " ++
        "-> {run:string, role:string, text}: starts a docs subagent." },
    .{ "subagent.review", "subagent.review{task:string, of?:string, pr?:string, " ++
        "issue?:string, fix?:string, query?:table | query_skip?:string, name?:string, " ++
        "model?:string, effort?:string, inline?:boolean, worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:string} -> " ++
        "{run:string, role:string, text}: starts a reviewer subagent for `of`." },
    .{ "subagent.eval", "subagent.eval{of:string, task?:string, goal?:string, " ++
        "accept?:string[], checks?:string[], query?:table | query_skip?:string, " ++
        "name?:string, model?:string, effort?:string, inline?:boolean, worktree?:boolean, " ++
        "lessons?:boolean, step?:integer, plan?:integer, brief?:string, group?:string, " ++
        "policy?:table, metadata?:table, request?:integer, strategy?:string} -> " ++
        "{run:string, role:string, text}: starts an evaluation reviewer for `of`." },
    .{ "subagent.integrate", "subagent.integrate{task:string, accept?:string[], " ++
        "of?:string, query?:table | query_skip?:string, name?:string, model?:string, " ++
        "effort?:string, inline?:boolean, worktree?:boolean, group?:string, " ++
        "metadata?:table, request?:integer, strategy?:string} -> " ++
        "{run:string, role:string, text}: starts an integrate subagent " ++
        "(workflow verb alias for kind=\"integrate\")." },
    .{ "subagent.summarize", "subagent.summarize{of?:string, scope?:string, task?:string, " ++
        "audience?:\"user\"|\"agent\", since?:cursor|ms, name?:string, model?:string, " ++
        "effort?:string, inline?:boolean, lessons?:boolean, step?:integer, plan?:integer, " ++
        "brief?:string, group?:string, policy?:table, metadata?:table, request?:integer, " ++
        "strategy?:string} -> {run:string, role:string, text}: starts a read-only summarize " ++
        "subagent." },
    .{ "subagent.specialist", "subagent.specialist{name:string, task:string, " ++
        "specialist?:string, query?:table | query_skip?:string, model?:string, " ++
        "effort?:string, inline?:boolean, worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:string} -> " ++
        "{run:string, role:string, text}: starts a named specialist subagent." },
    .{ "subagent.list", "subagent.list{ids?:string[], state?:string, match?:string, " ++
        "plan?:integer, step?:integer, merged?:boolean, has_worktree?:boolean, " ++
        "has_branch?:boolean, older_than?:string, tree?:boolean, orphans?:boolean, " ++
        "leftovers?:boolean, offset?:integer} -> 2 values: rows, text: lists subagents." },
    .{ "subagent.msg", "subagent.msg{to?:string (default: your parent), text:string, " ++
        "call?:boolean, reply?:integer, urgent?:boolean} -> {resumed?:string, text}: " ++
        "alias for msg{}; to an ended child resumes it with text." },
    .{ "subagent.cancel", "subagent.cancel{id:string, force?:boolean, reason?:string} -> " ++
        "{text}: cancels a running subagent." },
    .{ "subagent.status", "subagent.status{id?:string, activity?:boolean, brief?:boolean, " ++
        "minutes?:number (20)} -> {..., text}: default returns status of `id`; " ++
        "activity=true returns live progress (optional `id`, `minutes`); " ++
        "brief=true returns the run's brief/task and later messages (requires `id`)." },
    .{ "subagent.handoff", "subagent.handoff{id?:string, name?:string, model?:string, " ++
        "effort?:string, limit?:integer, give?:string, restart?:boolean|string, " ++
        "text?:string} -> {run, text} | {text}: read form (only `id`) returns the " ++
        "deterministic handoff packet; write forms rename or apply model/effort, tree slot " ++
        "limit (main only), give, or restart/resume." },
    .{ "subagent.cleanup", "subagent.cleanup{ids?:string[] | filters?:table, dry?:boolean, " ++
        "expect?:integer, discard?:boolean} -> {runs, text}: routes to worktree housekeeping; " ++
        "dry=true lists without deleting; expect=N mismatch deletes nothing and reports the " ++
        "count; unmerged commits or dirty source need discard=true." },
    .{ "subagent.wait", "subagent.wait{ids:string[], mail?:boolean, seconds?:number} -> " ++
        "{[id]={id, state, phase, reason, next?, since, report?, verdict?, verdict_by?, " ++
        "result?, text}, notice?, woke_by?, mail?}: waits until any listed subagent finishes " ++
        "(untimed, default 30, max 120); mail=true also wakes on mail." },
    .{ "agent", "agent.summarize{of:\"session\"|\"project\", since?:cursor|ms, " ++
        "audience?:\"user\"|\"agent\"} -> {run:string, role:string, text}: starts a " ++
        "read-only summarize subagent on a cheap model. " ++
        "agent.orchestrator{goal:string, accept:string[], limits?:string, query|query_skip} " ++
        "-> {run, text}: main only; starts an orchestrator that owns the goal. " ++
        "agent.oracle{question:string, handoff?:string, context?:\"handoff\"|\"full\", " ++
        "model?} -> string: a read-only consultant's answer; blocks until it ends. " ++
        "agent.status{} -> 2 values: rows, text: subagent.list{} for your subagents; read only, " ++
        "starts nothing." },
    .{ "agent.summarize", "agent.summarize{of:\"session\"|\"project\", since?:cursor|ms, " ++
        "audience?:\"user\"|\"agent\"} -> {run:string, role:string, text}: starts a " ++
        "read-only summarize subagent on a cheap model." },
    .{ "agent.orchestrator", "agent.orchestrator{goal:string, accept:string[], " ++
        "limits?:string, query?:table | query_skip?:string} -> {run:string, text:string}: " ++
        "main only; starts an orchestrator that owns the goal." },
    .{ "agent.oracle", "agent.oracle{question:string, handoff?:string, " ++
        "context?:\"handoff\"|\"full\", model?:string} -> string: a read-only consultant's " ++
        "answer; blocks until it ends." },
    .{ "agent.status", "agent.status{} -> 2 values: rows, text: subagent.list{} for your " ++
        "subagents; read only, starts nothing." },
    .{ "done", "done{status:\"pass\"|\"issues\"|\"blocked\", summary?:string, text?:string " ++
        "(alias for summary), checks?:\"from_run\"|({cmd:string, exit:integer}|{n:integer, " ++
        "pass:boolean, note?:string})[]|table (steps{} result), issues?:string[], " ++
        "not_checked?:string[], red_green?:string[]|{name:string, package?:string}[] " ++
        "(test names proven red before the fix and green at HEAD; record a red run by running " ++
        "tests{} before the fix so the test fails, then after the fix so it passes at HEAD, " ++
        "or pass red_green_verify=true to verify at merge base and HEAD), " ++
        "red_green_verify?:boolean, text_changes?:{path:string, before:string, after:string}[], " ++
        "cause?:string (fix root cause), answer?:string (investigate), " ++
        "findings?:{path:string, line:integer, claim:string, evidence:string}[], " ++
        "open_questions?:string[], doc_path?:string (design), slices?:{title:string, " ++
        "accept:string, files:string[]}[], decisions_needed?:string[], " ++
        "verdict?:\"approve\"|\"changes\"|\"pass\"|\"fail\", blockers?:string[], " ++
        "notes?:string[], criteria?:{text:string, verdict:\"pass\"|\"fail\", " ++
        "evidence:{cmd:string}|{path:string, line:integer}}[], " ++
        "rework?:{criterion:integer|string, hint:string}[], doing?:string, " ++
        "done_since?:{item:string, evidence:string}[], next?:string[], cursor?:string} -> " ++
        "{status:string, summary:string, summary_cut?:boolean, checks:{cmd, exit, origin}[], " ++
        "issues:string[], not_checked:string[], sha:string, branch:string, base:string, " ++
        "ahead:integer, dirty:boolean, no_changes:boolean, at:integer, line:string, " ++
        "red_green:{test, verdict, how, detail}[], kind:string, result:table}: your own work " ++
        "ends; the host closes its workflow step when the result validates as pass.\n" ++
        "Examples:\n" ++
        "  -- code pass: done{status=\"pass\", summary=\"added X\", " ++
        "checks={{cmd=\"zig build check -Dui=none\", exit=0}}}\n" ++
        "  -- fix pass: done{status=\"pass\", summary=\"fixed off-by-one\", " ++
        "cause=\"loop ended at len-1\", red_green={\"parse handles empty\"}, " ++
        "checks=\"from_run\"}\n" ++
        "  -- issues: done{status=\"issues\", summary=\"server fixed; gui unchecked\", " ++
        "issues={\"gui test not run\"}, not_checked={\"zig build gui_test\"}}" },
    .{ "deliver", "deliver{verb?:\"code\"|\"fix\"|\"investigate\"|\"design\"|\"docs\"|\"review\"" ++
        "|\"eval\", status:\"pass\"|\"issues\"|\"blocked\", summary?:string, checks?, result?} " ++
        "-> {..., line}: main, oracle or orchestrator (or a workflow's inline actor) ends an " ++
        "inline stage and records the validated result; for a workflow stage it returns the " ++
        "next stage brief or the end." },
    .{ "msg", "msg{to?:string (default: your parent), text:string, call?:boolean, reply?:integer, " ++
        "urgent?:boolean} -> {resumed?:string, text}: to an ended child of yours resumes it " ++
        "with the text (resumed is its id)." },
    .{ "wait", "wait{mail=true, seconds?:number, call?:integer} -> mail text, or nil and " ++
        "the text after the time (untimed, default 30, max 120); call=N: only the answer to " ++
        "your call #N. To wait for subagents, use subagent.wait{ids={...}, seconds?}." },
    .{ "changes", "changes{since?:cursor|ms, limit?:integer (max 50)} -> " ++
        "{items, cursor, cut, text}: commits, ended child runs, mail and checks in your " ++
        "subtree since your cursor, oldest first. Default calls advance the stored cursor " ++
        "when returned; since= (\"<at>:<kind>:<id>\" or ms integer) peeks and replays a " ++
        "page without saving the cursor. When cut=true, call changes{} again to continue." },
    .{ "claim", "claim{paths:string[], priority?:integer} -> true; a busy path raises its \"busy: " ++
        "...\" line, so the edit after it never runs." },
    .{ "check", "check{paths?:string[]} -> 3 values, not a table: local ok, report, items = " ++
        "check{...}. ok:boolean (true when clean), report:string (text), items:{path, line, " ++
        "col?, severity, message, symbol?, symbol_kind?, signature?, source?}[] (symbol: the " ++
        "enclosing definition of an error; source: the checker or language server); " ++
        "diagnostics do not raise." },

    .{ "decision", "decision{what:string, why:string, evidence:string (commit sha, file:line, doc path, " ++
        "bench row or URL), result?:string, step?:integer, plan?:integer} -> 2 values, not a " ++
        "table: local id, out = decision{...}. id:integer, out:string. decision{id=N, " ++
        "result=\"kept\"|\"reverted in <sha>\"} sets the result later; refusal raises. Shown by " ++
        "plan show, found by search{}." },
    .{ "me", "me() -> {id, name, state, kind=\"subagent\", phase, reason, plan, step} of " ++
        "this subagent; " ++
        "in a main session {id=\"sup:<session>\", name=\"main\", state=\"session\", " ++
        "kind=\"session\"}. parent(): its parent run; for a subagent a session started, the " ++
        "session's entry (msg{to=parent().id, text=...} reaches it). " ++
        "siblings() (the other runs of the same parent, a session too): array, " ++
        "live runs first." },
    .{ "tests", "tests{packages?:string[], names?:string[], seconds?:integer} -> {ok, passed, " ++
        "failed, skipped, cached, uncounted? (packages that passed without printing a " ++
        "count), timed_out, exit_code (exit), log, text, failures:{name, pkg, path, line, " ++
        "message (the first error; a test's other errors follow as \"(+N more errors: line L: " ++
        "...)\"), log_excerpt, frames:{path, line, col?, symbol?, signature?, text?}[] " ++
        "(symbol: the enclosing definition), body?, commit?}[], leaks:{name, pkg, path, " ++
        "line, kind, bytes}[], error?, stack? (a timeout: the stuck process)}; the project " ++
        "runner (checks.json). text: the summary, then the failures in fx2 rows per file of " ++
        "the top frame (line,test,message,in?,last_change?,code). body: the test proc of the " ++
        "first 3 failures; commit: the last commit of the file of the top frame." },
    .{ "stacks", "stacks{pid:integer} -> string: the stack of a running process this agent started, " ++
        "top frames per thread (macOS sample; Linux eu-stack or gdb; Python py-spy); other " ++
        "pids raise." },

    .{ "wait_for", "wait_for{path?:string | command?:string | pid?:integer, job?:string (owned " ++
        "background handle; path defaults to spill), match?:string, regex?:boolean, " ++
        "seconds?:integer (120), every?:number (2), fail?:string, progress?:string (integer " ++
        "capture regex), idle_seconds?:number, max_seconds?:integer} -> {found:boolean, " ++
        "reason, seconds, line?, tail, text, job?, producer_state?, exit?, counter?, " ++
        "last_progress_seconds?, extensions?, max_seconds?, window_bytes?, evidence?}. " ++
        "Legacy path/command/pid polling stays compatible. With job: bounded 64 KiB log " ++
        "window; native failure wins marker; exit without marker ends promptly; only " ++
        "increasing task counters permit bounded extension. fail/progress/idle/max options " ++
        "require job. Stop and script/job deadlines remain enforced; no kill/retry. See " ++
        "docs/codemode.md Producer-aware waits." },
    .{ "procs", "procs{match?:string, regex?:boolean} -> {items={{pid, ppid, etime, rss_kb, " ++
        "job?, command}}, text}: your running processes whose command line holds match " ++
        "(literal, | separates alternatives; regex=true: re.find); job is the session's " ++
        "background job (b1) the process runs under. Read only: it never signals." },
    .{ "disk", "disk{dir?:string, floor?:number} -> {free_gib:integer, cache_kib?:integer, " ++
        "ok:boolean, text:string}: free GiB on the volume of dir (default project root) and " ++
        "bounded .zig-cache size when present; reads stay inside the ls read scope of dir. " ++
        "With floor=N, raises when free disk is below N GiB." },
    .{ "remove", "remove{caches?:string[], dir?:string} -> {removed:string[], " ++
        "free_gib?:integer, job?:string, state?:string, ok?:boolean, text:string}: removes " ++
        "only the fixed build cache folders (.zig-cache, zig-out, zig-pkg; default " ++
        ".zig-cache and zig-out) under the project root or a git worktree listed by git " ++
        "worktree list. Refuses links (lstat) and checks bash policy on the equivalent rm -rf." },
    .{ "headless", "headless{scripts?:string[], seconds?:integer} -> tests{} fields plus " ++
        "results:{script, ok, step, line, expected, got, screenshot}[]." },
    .{ "steps", "steps{filters?:string[], check?:boolean, fmt?:boolean, tests?:boolean, " ++
        "names?:string[], packages?:string[], base?:string, seconds?:integer, dir?:string, " ++
        "env?:table, keep_going?:boolean, wait?:integer} | " ++
        "steps{{name, command, seconds?}|\"command\", ..., dir?:string, env?:table, " ++
        "keep_going?:boolean, wait?:integer, seconds?:integer} | steps{job:string, " ++
        "wait?:integer} -> {ok?, job?, state?, failed?:string, steps:{name, command, ok, exit, " ++
        "ms?, timed_out, tail, log?, spill?, lines?, failure_lines?, running?, runner?, " ++
        "failures?, leaks?, results?, error?}[], not_run:string[], text}: lane-check mode " ++
        "runs project check/fmt/tests; command-list mode runs commands in order (pass " ++
        "checks=\"from_run\" to done{})." },
    .{ "gate", "gate{seconds?:integer, wait?:integer (150), job?:string} -> steps{} result plus job " ++
        "and state for the checks.json \"gate\" list (a runner id or a command each, in " ++
        "order), run as one background job: it waits up to wait s; while the job runs, " ++
        "state=\"running\", ok=nil, the steps so far (the running one has running=true) and " ++
        "text naming gate{job=ID} to wait again. None configured raises with the format." },
    .{ "git", "git{base?:ref, rev?:ref, range?:\"A..B\", staged?:boolean, dir?:string, " ++
        "paths?:string[], names?:string[], hunks?:boolean, log?:integer (5), files?:boolean, " ++
        "context?:integer (3), audit?:boolean} -> text: branch, status, log, diff stat, " ++
        "diff --check, hunks (staged=true: index-only git diff --cached; hunks=true: patches; " ++
        "paths={\"src/a.c\"} scopes it). show=\"REV:PATH\" (from?:integer, symbols?:boolean); " ++
        "blame={path, from?, to?}|{path, symbol}; history={path, symbol, n?}.\n" ++
        "Typed native verbs (all return {ok, exit, action, sha?, branch?, changed?, conflicts?, " ++
        "items?, stdout, stderr, text}; policy-gated, no shell):\n" ++
        "  Read: git.status{paths?}, git.diff{staged?, stat?, names?, hunks?, context?, " ++
        "base?, rev?, range?, paths?}, " ++
        "git.log{base?, rev?, range?, limit?, files?, paths?}, " ++
        "git.show{spec?|rev?, path?, from?, stat?}, git.blame{path, from?, to?}, " ++
        "git.rev_parse{ref?, short?, verify?, abbrev_ref?, top_level?}, " ++
        "git.branches{all?, remotes?, limit?}, git.tags{pattern?, limit?}, " ++
        "git.stashes{limit?}.\n" ++
        "  Write: git.add{paths?|all?|update?}, " ++
        "git.commit{message?, all?, amend?, allow_empty?, no_edit?, paths?}, " ++
        "git.cherry_pick{rev?|revs?, mode?=\"pick\"|\"abort\"|\"continue\"|\"skip\", " ++
        "no_commit?}, git.merge{ref?, mode?=\"default\"|\"ff_only\"|\"no_ff\"|\"squash\"|" ++
        "\"abort\"|\"continue\", ff_only?, message?}, " ++
        "git.rebase{onto?, mode?=\"start\"|\"abort\"|\"continue\"|\"skip\", autostash?}, " ++
        "git.switch{branch, create?, start_point?, detach?, force?}, " ++
        "git.branch{action?=\"list\"|\"create\"|\"delete\"|\"rename\", " ++
        "name?, new_name?, start_point?, all?, remotes?, limit?, force?}, " ++
        "git.tag{action?=\"list\"|\"create\"|\"delete\", name?, target?, message?, " ++
        "pattern?, limit?, force?}, " ++
        "git.stash{action?=\"list\"|\"push\"|\"pop\"|\"apply\"|\"drop\"|\"show\", " ++
        "message?, index?, paths?, include_untracked?, limit?}, " ++
        "git.restore{paths, staged?, worktree?, source?}, " ++
        "git.reset{mode?=\"mixed\"|\"soft\"|\"hard\"|\"merge\"|\"keep\", ref?, paths?}, " ++
        "git.fetch{remote?, refspec?, prune?, tags?, all?}, " ++
        "git.pull{remote?, branch?, rebase?, ff_only?}, " ++
        "git.push{remote?, refspec?, mode?=\"normal\"|\"force_with_lease\"|\"tags\"|" ++
        "\"delete\", set_upstream?}, " ++
        "git.rm{paths, cached?, recursive?, force?}, git.mv{source, destination, force?}. " ++
        "Use signature(\"git.<verb>\") for full verb fields." },
    .{ "search", "search{query:string (q=, text=), in?:\"lessons\"|\"plans\"|\"reports\" or a list (all), " ++
        "limit?:integer (8; k=, n=)} -> {items={{source, path, line, title, snippet, " ++
        "score}}, fts, text}: BM25 ranked, title hits first; text is one line per hit plus " ++
        "its snippet. Lessons: docs/lessons/**/*.md by heading (project setting \"lessons\"); " ++
        "plans: plan entries and decisions; reports: subagent final reports." },
    .{ "lessons", "lessons{about?:string (query=, q=, text=), file?:string (path=), symbol?:string, " ++
        "since?:\"2026-11-01\"|\"7d\"|days, topic?:string, limit?:integer (5, max 20), " ++
        "items?:boolean} -> text: one block per lesson (title, topic, dates, verified " ++
        "commit, symptom, cause, fix, cites and whether they still exist), or \"no lesson " ++
        "about <about>\". lessons{id=N}: the record; full=true: its Markdown file. " ++
        "items=true: {{id, topic, title, created, updated, verified, symptom, cause, fix, " ++
        "body, cites, symbols, missing, missing_symbols, stale, needs_trim, path, " ++
        "cites_line}}." },
    .{ "lesson", "lesson{topic:string, title?:string, symptom:string (problem=), cause:string, " ++
        "fix:string|string[] (rule=), cites?:string[] (\"path\" or \"path:Name\"; files=, " ++
        "paths=), body?:string} -> \"lesson N saved: docs/lessons/<topic>/<slug>.md\". About " ++
        "1200 bytes in all, symptom and cause 1-2 lines each; over a cap it raises naming " ++
        "the field. lesson{id=N, ...} updates the fields given; lesson{id=N, verified=true} " ++
        "stamps HEAD." },

    .{ "re", "re.find(s, re, init?, flags?) -> start, end, captures... | nil; re.match -> " ++
        "captures | nil; re.gmatch(s, re, flags?) -> iterator; re.gsub(s, re, repl, n?, " ++
        "flags?) -> string, count (repl: string with %0-%9, table or function). Regex: \\d \\w " ++
        "\\s \\b . [a-z] (...) (?:...) * + ? {n,m} *? | ^ $; no backreferences or lookaround; " ++
        "match the neighbour too and put it back from a group: (?<=_)x -> (_)x with %1y; " ++
        "x(?=_) -> x(_) with y%1; (?<![A-Za-z])x -> ([^A-Za-z])x with %1y (or \\bx when a " ++
        "word edge is enough); at most 9 groups. flags: i (ignore case), m (^ and $ at line " ++
        "bounds), x (ignore spaces). Linear time. string.find/match/gmatch/gsub: Lua " ++
        "patterns." },
    .{ "fmt", "fmt(format, ...) -> string; string.format is the same: %s %d %i %f %g %e %x %X %o " ++
        "%c %q %%, with flags, width and precision; %v is %s of any value (a table as JSON)." },

    .{ "parent", "me() -> {id, name, state, kind=\"subagent\", phase, reason, plan, " ++
        "step} of this subagent; " ++
        "in a main session {id=\"sup:<session>\", name=\"main\", state=\"session\", " ++
        "kind=\"session\"}. parent(): its parent run; for a subagent a session started, the " ++
        "session's entry (msg{to=parent().id, text=...} reaches it). " ++
        "siblings() (the other runs of the same parent, a session too): array, " ++
        "live runs first." },

    .{ "siblings", "me() -> {id, name, state, kind=\"subagent\", phase, reason, plan, " ++
        "step} of this subagent; " ++
        "in a main session {id=\"sup:<session>\", name=\"main\", state=\"session\", " ++
        "kind=\"session\"}. parent(): its parent run; for a subagent a session started, the " ++
        "session's entry (msg{to=parent().id, text=...} reaches it). " ++
        "siblings() (the other runs of the same parent, a session too): array, " ++
        "live runs first." },
    .{ "pick", "pick(r, fields:string[], max?:integer (200)) -> {items (each: the fields asked, " ++
        "plus path and line when the item has them), shown, total? (r's when known), " ++
        "truncated (r's truncated/more/partial, or true when max cut), path? (r's), text " ++
        "(one \"path:line field=value\" row each)}: a bounded projection of a structured " ++
        "result's items (or a list of item tables, or one record such as tests{}'s result as " ++
        "one row). A field no item has raises with the valid ones. Debug loop: locate " ++
        "evidence (grep{}, query{}, read{}), state a hypothesis, make the smallest " ++
        "fix, check{} and tests{}, then review git{}." },
    .{ "contract", "contract(name:string) -> {name, kind:\"tool\"|\"helper\", args={source, strict?, " ++
        "lenient?, types?, variants={{fields:string[], required:string[]|nil (nil: " ++
        "unknown)}}} or {unknown=true}, returns={{mode, when, " ++
        "shape:\"string\"|\"table\"|\"values\"|\"map\", required?, optional?, item?, fields?, note?, " ++
        "values?, unknown?}}, text}: the argument contract from the native schema or the " ++
        "helper's own check, and the result of each mode; an unknown part says unknown. " ++
        "tostring gives one line per part." },

    .{ "db", "db{name?:\"project\"|\"session\"|\"planner\"|\"ymir\"|id|path (project), " ++
        "sql:string, args?:any[], limit?:integer (200, max 2000), schema?:boolean, " ++
        "project?:string} -> {columns, rows={{col=value}}, " ++
        "count, more, text}: one read-only SELECT (or PRAGMA table_info); a session or run " ++
        "id opens its session.db, also another session's unless its settings lock it. Tables " ++
        "and columns that hold credentials are refused. project and planner show only your " ++
        "session tree (your session and its runs): run, event, mail, kv, run_result, " ++
        "run_test, run_summary and planner tables read through views of it; other tables of " ++
        "project.db and planner.db, main.<table> and EXPLAIN are refused (use query{}). " ++
        "ymir is the state folder's ymir.db: kv (the values as text), model_price, and the " ++
        "queue, ask_log and usage_ledger rows of your session tree. " ++
        "Cells past 4000 bytes are cut. tostring gives a tab table. schema=true (no sql): " ++
        "every table with its columns and the project's db notes (.ymir/notes.json); rows " ++
        "{table, columns, note}." },
    .{ "query", "query{from:entity|table|qid, db?:string, path?:string|qid, " ++
        "paths?:string[]|qid, files?:string[], glob?:string, lang?:string, " ++
        "where?:{field=value|{eq,ne,gt,lt,ge,le,like,[\"in\"],not_in,null,contains," ++
        "icontains,prefix,suffix,between,any,not}}, select?:field|field[], " ++
        "group?:field|field[], agg?:{alias={count|sum|avg|min|max}}, having?:{...}, " ++
        "order?:field|field[] (\"field\", \"-field\", \"+field\", \"field asc|desc\"), " ++
        "limit?:integer, offset?:integer, " ++
        "format?:\"table\"|\"rows\"|\"map\"|\"values\"|\"grouped\"|\"summary\", by?:field, " ++
        "value?:field, slice?:bool, full?:bool, with?:{...}, continue?:qid, recall?:qid, " ++
        "queries?:{...}|[{...}], match?:string, inside?:string, not_inside?:string, " ++
        "contains?:string, literal?:string, captures?:string[], count?:true, " ++
        "of?:session|run, project?:string, partial?:bool, rev?:string, range?:string, " ++
        "base?:string, staged?:boolean, window?:integer, symbol?:string, from_line?:integer, " ++
        "to_line?:integer, callee?:string, tail?:integer|bool, to?:table, pipe?:table, " ++
        "on?:\"same\"|\"under\"|\"mentions\", keep?:column|column[]} -> " ++
        "{rows, count, more, qid, text}: unified declarative query across Repo/AST, " ++
        "structured files, dep/call graph, Git, observability, Ymir data, and SQLite DBs.\n" ++
        "Backends & Entities:\n" ++
        "- Repo & AST (path/paths/glob/lang/match or repo entity): files, symbols, calls, " ++
        "strings, comments, imports, refs, headings, code_blocks, links, pairs; AST: " ++
        "from=\"ast\", lang=\"zig\"|..., match=\"(S-expr)\", inside?, not_inside?, captures?. " ++
        "Repo batch: queries={{id=\"a\",...},{id=\"b\",from=\"a\",...}}. symbols: line is " ++
        "the line of the name, after its attributes or decorators; end_line is the last " ++
        "line. files: path, lang, bytes, lines, ext, frecency, mtime (s; modified), and " ++
        "kind (file|dir; type), ignored, tree_size: naming one of these adds folder rows; " ++
        "where={ignored=true} lists what the walk skips (.zig-cache); contains on a file " ++
        "over the byte bound gives partial_reason=file_bytes_max and files_unread.\n" ++
        "- Structured Files (zero shell-out, confined): json, jsonl, sections, zon, toml, " ++
        "csv, env (secret-masked). Scope via path= or files=/paths=.\n" ++
        "- Dep & Call Graph (Tree-sitter, zero LSP): imports, callers (callee=). Passing " ++
        "match/inside/not_inside/captures on imports routes to Repo/AST.\n" ++
        "- Git & Arch: commits, diff, hunks, blame (from_line/to_line), status, branches, " ++
        "git_coupled, git_churn, symbol_history (symbol=, window=, rev=, range=, base=).\n" ++
        "- Observability: logs (path=/paths=, tail=), procs, diagnostics.\n" ++
        "- Ymir entities (default, no db=): runs, events, mail, messages, settings, " ++
        "session_settings, kv, lessons, plans, steps, criteria, entries, decisions, " ++
        "plan_runs, plan_sessions, reports, checks, projects, sessions, branches, reviews, " ++
        "created, backlog, requests, commitments, commitment_parts, strategies. Dot-paths " ++
        "traverse relations (runs: plan.title); of= reads another session/run.\n" ++
        "- Generic SQLite (db=\"project\"|\"planner\"|\"session\"|<run_id>|\"path/to.db\"): " ++
        "from=\"<table>\" (or \"tables\"/\"schema\"); auto-FK dot-path LEFT JOINs; " ++
        "with={cte={...}}; queries={a={...},b={...}} named batch.\n" ++
        "Operators & Safe Aliases:\n" ++
        "- Canonical keys (do not use table/filter/fields/sort): from (not table), " ++
        "where (not filter), select (not fields), order (not sort; supports \"-field\" or " ++
        "\"field desc\").\n" ++
        "- Where operator aliases: one_of/any_of -> in, starts_with -> prefix, ends_with -> " ++
        "suffix. Ymir column aliases: mail (from->sender, to->recipient, created_at->at), " ++
        "runs (head->branch, summary->answer, created_at->created), plans/lessons/steps/" ++
        "decisions/entries/messages/events (created_at/updated_at).\n" ++
        "- Times: runs created/ended and mail at (ms), commits/blame/symbol_history date " ++
        "and files mtime (s) take \"-7d\", \"-90m\", \"-30s\" (before now) or " ++
        "\"2026-12-01\" (00:00 UTC).\n" ++
        "Handles, Pipelines & Handoffs (qid):\n" ++
        "- Every query returns r.qid. Page: continue=r.qid; refine: from=r.qid; reprint: " ++
        "recall=r.qid; cross-backend pipe: query{from=r.qid, to=\"<table>\"} (or pipe=) or " ++
        "query{from=\"<table>\", paths=r.qid}. on= matches source paths: \"same\" (default, " ++
        "the target reads them), \"under\" (a target path, runs: worktree, holds or lies " ++
        "in one), \"mentions\" (a target text cell names one; keeps the target's path=). " ++
        "keep={\"commits\"} copies source columns onto each row (source_<name> when the " ++
        "target has the name).\n" ++
        "- Deterministic subagent handoff: subagent.code{task=..., accept={\"<check>\"}, " ++
        "query={{clone=r.qid}}}.\n" ++
        "Combos:\n" ++
        "1. Symbols -> callers -> git_churn: local s=query{from=\"symbols\",path=\"src\"," ++
        "where={name=\"send\"}}; local c=query{from=s.qid,to=\"callers\",callee=\"send\"}; " ++
        "text(query{from=c.qid,to=\"git_churn\",window=50})\n" ++
        "2. Structured files (json/zon/toml/sections): query{from=\"json\",path=\"config\"," ++
        "where={key=\"port\"}}\n" ++
        "3. Explore -> read -> edit -> check: local q=query{from=\"symbols\",path=\"src\"," ++
        "where={name=\"foo\"}}; local p=q.rows[1].path; " ++
        "text(read{path=p,symbol=\"foo\"}); " ++
        "claim{paths={p}}; edit{path=p,lines={a,b},replace=...}; check{paths={p}}\n" ++
        "4. Handoff qid: subagent.code{task=...,accept={\"<check>\"},query={{clone=r.qid}}}\n" ++
        "5. Tail log errors: query{from=\"logs\",path=\"run.log\",tail=200," ++
        "where={level=\"error\"}}\n" ++
        "Ymir entity fields:\n" ++
        "runs: id, state, plan, step, created, task, model, cost, error, answer; plan -> " ++
        "plans, parent -> runs\n" ++
        "events: seq, at, run, kind, text; run -> runs\n" ++
        "mail: id, at, sender, recipient, text, reply_to, read; sender, recipient -> runs\n" ++
        "messages (of=): n, at, role, tool, model, error, input, output\n" ++
        "settings/session_settings/kv: key, value\n" ++
        "lessons: id, topic, title, symptom, cause, fix\n" ++
        "plans: id, title, state; steps: plan, n, title, state, who, brief; criteria: plan, " ++
        "n, k, text, pass; entries: id, plan, n, kind, verdict, author, body; decisions: " ++
        "id, plan, n, what, why, evidence, result, author, created\n" ++
        "plan_runs: plan, step, run, role, at, state; plan_sessions: plan, session, role, " ++
        "at; reports: run, at, status, summary; checks: run, at, kind, ok, exit, passed" },
    .{ "transcript", "transcript{id?:session or run id (\"session\": this one), " ++
        "role?:\"user\"|\"assistant\"|\"toolResult\", tool?:string, grep?:string, from?:integer, " ++
        "last?:integer, limit?:integer (50), project?:string} -> " ++
        "{items={{n, at, role, tool, text}}, more, source?, text}: a conversation's messages " ++
        "from its session.db agent_message (text: the message text and tool calls, thinking " ++
        "left out)." },

    .{ "workflow", "workflow.start{code?:string | path?:string | name?:string, args?:any, " ++
        "inline?:boolean, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}; workflow.run{code?:string | path?:string | name?:string, " ++
        "args?:any, inline?:boolean, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}; workflow.resume{ref:string} -> {run:string, text:string}; " ++
        "workflow.patch{run:string, code:string} -> {run:string, text:string}." },
    .{ "workflow.start", "workflow.start{code?:string | path?:string | name?:string, " ++
        "args?:any, inline?:boolean, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}: main only; starts a durable workflow (code, path, or " ++
        "named workflow) that runs on its own; its end comes as mail. inline=true: one " ++
        "background actor runs its stages and ends each with deliver{}." },
    .{ "workflow.run", "workflow.run{code?:string | path?:string | name?:string, args?:any, " ++
        "inline?:boolean, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}: starts a durable workflow from inline Lua (code), a " ++
        "workspace file (path inside the workspace after symlink resolution, 64 KiB cap), or " ++
        "a saved/native workflow name. Without inline it is the orchestrator's form. " ++
        "inline=true or a first line `--- inline=true`: text is the first stage brief; " ++
        "end each stage with deliver{}." },
    .{ "workflow.resume", "workflow.resume{ref:string} -> {run:string, text:string}: resumes " ++
        "a workflow run by id or name from its journal." },
    .{ "workflow.patch", "workflow.patch{run:string, code:string} -> " ++
        "{run:string, text:string}: patches a failed or paused workflow's Lua code and " ++
        "resumes it from its journal." },
    .{ "text", "text(v) -> nothing: adds v to the script's output (a string as it is; a table as " ++
        "JSON, an array of like objects as a TOON table, or its text when it has one). One " ++
        "call per value: text(a); text(b), or text(a..b)." },
    .{ "print", "print(...) -> nothing: like text, the values joined by a space." },
    .{ "console.log", "console.log(...) -> nothing: like print (console.info, warn, error and debug too)." },
    .{ "store", "store(key:string, value) -> nothing: keeps value (any JSON value) under key for " ++
        "later scripts of this session; load(key) gives it back." },
    .{ "load", "load(key:string) -> the value store(key, value) kept, or nil. Not Lua's load: there " ++
        "is no code loading." },
    .{ "outcome", "outcome() -> {ms, exit?, killed?, ...} | nil: the facts of the last finished call." },
    .{ "lines", "lines(path:string) -> iterator of line:string, n:integer: for l, n in lines(path) " ++
        "do ... end over a file of any size (a text with newlines: its lines). Not " ++
        "string.lines." },
    .{ "string.lines", "string.lines(s:string) -> iterator of one line each (s:lines() too): for l in " ++
        "string.lines(s) do ... end. An iterator, not a table: no [1] and no #." },
    .{ "string.trim", "string.trim(s:string) -> s without spaces at both ends (s:trim() too)." },
    .{ "string.replace", "string.replace(s:string, old:string, new:string) -> 2 values: text:string, " ++
        "count:integer. Plain text, no pattern (s:replace(old, new) too)." },
    .{ "json.encode", "json.encode(v) -> string: JSON text of v (nil is null; json.array{} and " ++
        "json.object{} force an empty [] or {})." },
    .{ "json.decode", "json.decode(s:string) -> the value: tables for arrays and objects, json.null for " ++
        "null. Bad JSON raises." },
    .{ "json.array", "json.array(t?) -> t marked as a JSON array (json.encode(json.array{}) is [])." },
    .{ "json.object", "json.object(t?) -> t marked as a JSON object (json.encode(json.object{}) is {})." },
    .{ "stat", "stat{path:string} -> {path, exists:boolean, kind?:\"file\"|\"dir\"|" ++
        "\"symlink\"|\"other\", size?:integer, mtime_ns?:integer, is_dir:boolean, " ++
        "is_file:boolean, text}: facts of the path itself (a link is not followed) under the " ++
        "read policy; a missing path is exists=false, a refused path raises." },
    .{ "disk_free", "disk_free{path?:string (the workspace root)} -> {path, " ++
        "free_bytes:integer, total_bytes:integer, text}: the space of the path's volume " ++
        "under the list policy; raises where statvfs is not available." },
    .{ "params", "params: the codemode call's optional \"params\" JSON value (object, array " ++
        "or scalar), decoded to Lua before the code runs; nil without one." },
    .{ "read", "read{path?:string, lines?:boolean|{a,b}|{{a,b},...}, offset?:integer, " ++
        "limit?:integer, whole?:boolean, json?:boolean, jsonl?:boolean, tail?:integer|boolean, " ++
        "match?:string, match_regex?:boolean, max_bytes?:integer, " ++
        "region?:integer|{line:integer, context?:integer}, symbol?:string, " ++
        "symbols?:string[], outline?:boolean, kinds?:string[], body?:boolean, " ++
        "skeleton?:boolean, callees?:boolean, callers?:boolean, full?:boolean, " ++
        "paths?:string[]|qid, qid?:string} -> text (plain read; {structured=true} -> " ++
        "{path, first, last, total, lines} | {path, items}) or text-printable table " ++
        "{mode, entries, paths, content?, lines?, data?, json?, rows?, truncated, text} " ++
        "(unified options). Bare read{path} reads whole file up to 800 lines." },
    .{ "edit", "edit{path:string, lines:{a,b}, replace:string, dry?:boolean} | " ++
        "edit{path:string, line:integer, last?:integer, before|after|replace:string, " ++
        "dry?:boolean} | edit{path:string, edits:{{lines:{a,b}, replace:string} | " ++
        "{line:integer, before|after|replace:string}, ...}, dry?:boolean} | " ++
        "edit{glob|paths|qid, find:string, with:string, mode?:string, regex?:boolean, " ++
        "kinds?:string[], expect?:integer, dry?:boolean} | edit{glob|paths|qid, " ++
        "steps:{{find,with,...}|{insert,before|after}|{delete,...}}, mode?:string, " ++
        "expect?:integer, dry?:boolean} -> {ok, files_changed, edits_applied, changed_paths, " ++
        "mode, text}. Atomic per call; positional edits use inclusive line numbers from read{}." },
    .{ "grep", "grep{pattern?:string | patterns?:string[], path?:string, glob?:string, " ++
        "ext?:string, regex?:boolean, literal?:boolean, case?:string, count?:boolean, " ++
        "depth?:integer, limit?:integer, max?:integer, context?:integer, expand?:string, " ++
        "body?:boolean} -> {rows, paths, groups?, qid, mode, total, truncated, text} " ++
        "(text only when context, expand, or body is set). Omit pattern to list files. " ++
        "Pipes via r.qid into read{paths=r.qid} and edit{paths=r.qid, find=..., with=...}." },
    .{ "http", "http{url:string, method?:string, headers?:table, query?:table, body?:string, " ++
        "json?:any, body_kind?:string, auth?:table, credentials?:table, " ++
        "credential_bindings?:table, timeout_ms?:integer, max_response_bytes?:integer} -> " ++
        "{ok, status, headers, body, json?, truncated?, redacted?, text}: vault-backed HTTPS " ++
        "with response redaction." },
    .{ "help", "help(query:string, opts?:{kind?:string, limit?:integer}) -> string: live " ++
        "search over built-ins, MCP tools, recipes, plugins, glossary, and rules." },
    .{ "recipe", "recipe.list{} | recipe.save{name, description, body, inputs?} | " ++
        "recipe.load{name} | recipe.run{name, args?|inputs?} -> text/table: saved Lua macros." },
    .{ "recipe.list", "recipe.list{} -> {items, text}: lists saved project recipes." },
    .{ "recipe.save", "recipe.save{name:string, description:string, body:string, " ++
        "inputs?:table[]} -> {name, path, text}: saves a project recipe." },
    .{ "recipe.load", "recipe.load{name:string} -> {name, description, inputs, body, text}: " ++
        "loads a saved recipe definition." },
    .{ "recipe.run", "recipe.run{name:string, args?:table, inputs?:table} -> any: runs a " ++
        "saved recipe with args." },
    .{ "continue", "continue{run:string} -> resumes a paused wait script with locals intact " ++
        "(must be the sole statement in the script)." },
    .{ "resume", "resume{run:string, edit?:integer, lines?:{a,b}, line?:integer, " ++
        "last?:integer, replace?:string, before?:string, after?:string} | " ++
        "resume{run:string, code:string} -> patches a failed kept script and resumes it " ++
        "(must be the sole statement in the script)." },
    .{ "mark", "mark{paths?:string[]} -> mark_id:string: snapshots file hashes for revert()." },
    .{ "revert", "revert(mark_id:string) | revert{mark_id, always?:boolean} -> {reverted, " ++
        "text}: restores files changed since mark_id in reverse order." },
    .{ "pr", "pr{number?:integer, pr?:integer, query?:string, state?:string, limit?:integer, " ++
        "page?:integer, repo?:string} | pr.<verb>{...} -> {ok, ..., text}: read, search, " ++
        "review, and manage GitHub pull requests (verbs: get, list, search, create, edit, " ++
        "close, reopen, merge, diff, files, checks, comments, comment, review_comments, " ++
        "reply, edit_comment, review; call signature(\"pr.<verb>\"))." },
    .{ "issue", "issue{number?:integer, issue?:integer, query?:string, state?:string, " ++
        "labels?:string[], limit?:integer, page?:integer, repo?:string} | issue.<verb>{...} " ++
        "-> {ok, ..., text}: read, search, and manage GitHub issues (verbs: get, list, " ++
        "search, create, edit, close, reopen, comments, comment, edit_comment; call " ++
        "signature(\"issue.<verb>\"))." },
    .{ "decide", "decide{what:string, why:string, evidence:string, result?:string, " ++
        "step?:integer, plan?:integer} | decide{id:integer, result:string, plan?:integer} -> " ++
        "{plan, decision, text}: records or resolves a decision." },
    .{ "backlog", "backlog{add?:string, kind?:\"task\"|\"question\", id?:integer, " ++
        "done?:string, blocked?:string, state?:string, answer?:string} -> {id, state, text}: " ++
        "adds or updates a session backlog item." },
    .{ "branch", "branch{run:string, disposition:\"held_for_user\"|\"rejected\"|" ++
        "\"superseded\", reason:string} | branch{prune:true, run?:string, runs?:string[], " ++
        "confirm?:boolean} -> {..., text}: records branch disposition or prunes branches." },
    .{ "request", "request{text?:string, kind?:string, id?:integer, state?:string, " ++
        "run?:string, rank?:integer, done?:string, blocked?:string, decision?:integer} -> " ++
        "{id, kind, state, text, run, rank, session, decision}: creates or updates a backlog " ++
        "request." },
    .{ "commitment", "commitment{add?:string, kind?:string, source?:table, parts?:table[], " ++
        "run?:string, id?:integer, part?:integer, state?:string, branch?:string, " ++
        "commit?:string, gate?:string, test?:string, reason?:string, check?:boolean, " ++
        "file?:string} -> {..., text}: tracks commitments and completion gates." },
    .{ "skill", "skill{load?:string | drop?:string | select?:string | deselect?:string} -> " ++
        "text: loads, drops, selects, or deselects one named skill per call." },
    .{ "console", "console.log(...) | .info(...) | .warn(...) | .error(...) | .debug(...) " ++
        "-> nothing: prints values joined by a space." },
    .{ "json", "json.encode(v) -> string; json.decode(s) -> value; json.array(t?) -> t; " ++
        "json.object(t?) -> t; json.null." },
    .{ "run", "run{cmd?:string | command?:string | argv?:string[], cwd?:string, dir?:string, " ++
        "env?:table, timeout?:integer, background?:boolean, job?:string, wait?:integer, " ++
        "kill?:boolean, status_only?:boolean} -> text (or {ok, exit, text, tail, spill, ms, " ++
        "timed_out, job, state} with {structured=true}). Native fast-path for unambiguous " ++
        "reads; OS-neutral shell fallback for builds/tests." },
    .{ "signature", "signature(name:string) -> string: the call form of a tool or helper, its fields and " ++
        "what it returns. \"-> 2 values\" means several values, not a table: local a, b = " ++
        "f{...}." },
});

pub const STRUCTURED = std.StaticStringMap([]const u8).initComptime(.{
    .{ "run", "{text, ok:boolean, exit:integer, ms:integer, timed_out:boolean, " ++
        "killed?:\"timeout\"|\"cancelled\", lines:integer, bytes:integer (the whole output), " ++
        "tail:string (its last 30 lines, at most 2 KB), spill?:string (the file with the " ++
        "whole output when text is cut: for l in lines(r.spill) do ... end), job?:string, " ++
        "state?:\"running\"|\"ended\"|\"timeout\"|\"cancelled\" (background=true and job=ID calls; " ++
        "exit is -1 while it runs, spill its output file), metadata} -- a failed exit does " ++
        "not raise (r.exit, r.ok); a refused call does" },
    .{ "read", "{path, first, last, total, lines:string[]} with raw lines, no number prefix (the " ++
        "file at most 1 MiB); with symbol, outline or region: {path, items={{name, kind, " ++
        "first, last, line, signature, parent?, depth, path?}}}; with symbols or kinds+body: " ++
        "items have text (raw lines), and more (over the cap, no text), ambiguous={{name, " ++
        "items}}, missing={{name, nearest}}" },
    .{ "grep", "{items={{path, line, col?, text, symbol?, kind?, last?, def?:{name, kind, first, " ++
        "last}, before?:{line,text}[], after?:{line,text}[]}}, truncated:boolean}; symbol: " ++
        "the enclosing declaration, last its last line, kind: " ++
        "definition|call|use|comment|string|test; def with expand=\"definition\"; with " ++
        "body=true: {items={{path, name, kind, first, last, line, signature, depth, text}}, " ++
        "more?, outside:string[]}" },
});

pub const Variant = struct {
    fields: []const []const u8,
    /// Null means the required fields are not known.
    required: ?[]const []const u8,
    /// Optional per-field type/shape descriptions matching `fields` in declaration order.
    types: []const []const u8 = &.{},
};

pub const Arguments = struct {
    lenient: bool = false,
    variants: []const Variant,
};

pub const ARGUMENTS = std.StaticStringMap(Arguments).initComptime(.{
    .{ "changes", Arguments{ .variants = &.{
        .{
            .fields = &.{ "since", "limit" },
            .required = &.{},
        },
    } } },
    .{ "db", Arguments{ .variants = &.{
        .{
            .fields = &.{ "name", "sql", "args", "limit", "schema", "project" },
            .required = null,
        },
    } } },
    .{ "ask_user", Arguments{ .variants = &.{
        .{
            .fields = &.{"questions"},
            .required = &.{"questions"},
        },
    } } },
    .{ "backlog", Arguments{ .variants = &.{
        .{
            .fields = &.{ "add", "kind", "id", "done", "blocked", "state", "answer" },
            .required = &.{},
        },
    } } },
    .{ "branch", Arguments{ .variants = &.{
        .{
            .fields = &.{ "run", "disposition", "reason", "prune", "runs", "confirm" },
            .required = &.{},
        },
    } } },
    .{ "claim", Arguments{ .variants = &.{
        .{
            .fields = &.{ "paths", "priority" },
            .required = &.{"paths"},
        },
    } } },
    .{ "commitment", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "add",    "kind",   "source", "parts", "run",    "id",    "part", "state",
                "branch", "commit", "gate",   "test",  "reason", "check", "file",
            },
            .required = &.{},
        },
    } } },
    .{ "continue", Arguments{ .variants = &.{
        .{
            .fields = &.{"run"},
            .required = &.{"run"},
        },
    } } },
    .{ "decide", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "result", "plan" },
            .required = &.{ "id", "result" },
        },
        .{
            .fields = &.{ "what", "why", "evidence", "result", "step", "plan" },
            .required = &.{ "what", "why", "evidence" },
        },
    } } },
    .{ "decisions", Arguments{ .variants = &.{
        .{
            .fields = &.{ "query", "limit", "id", "offset" },
            .required = &.{},
        },
    } } },
    .{ "decision", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "result", "plan" },
            .required = &.{ "id", "result" },
        },
        .{
            .fields = &.{ "what", "why", "evidence", "result", "step", "plan" },
            .required = &.{ "what", "why", "evidence" },
        },
    } } },
    .{ "disk", Arguments{ .variants = &.{
        .{
            .fields = &.{ "dir", "floor" },
            .required = &.{},
        },
    } } },
    .{ "deliver", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "verb",         "result",   "status",           "summary",   "text",
                "checks",       "issues",   "not_checked",      "red_green", "red_green_verify",
                "text_changes", "cause",    "answer",           "findings",  "open_questions",
                "doc_path",     "slices",   "decisions_needed", "verdict",   "blockers",
                "notes",        "criteria", "rework",
            },
            .required = &.{},
        },
    } } },
    .{ "done", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "status",         "summary",     "text",       "checks",
                "issues",         "not_checked", "red_green",  "red_green_verify",
                "text_changes",   "cause",       "answer",     "findings",
                "open_questions", "doc_path",    "slices",     "decisions_needed",
                "verdict",        "blockers",    "notes",      "criteria",
                "rework",         "doing",       "done_since", "next",
                "cursor",
            },
            .required = &.{"status"},
            .types = &.{
                "\"pass\"|\"issues\"|\"blocked\"",
                "string",
                "string (alias for summary)",
                "\"from_run\"|({cmd:string, exit:integer}|" ++
                    "{n:integer, pass:boolean, note?:string})[]|table",
                "string[]",
                "string[]",
                "string[]|{name:string, package?:string}[]",
                "boolean",
                "{path:string, before:string, after:string}[]",
                "string",
                "string",
                "{path:string, line:integer, claim:string, evidence:string}[]",
                "string[]",
                "string",
                "{title:string, accept:string, files:string[]}[]",
                "string[]",
                "\"approve\"|\"changes\"|\"pass\"|\"fail\"",
                "string[]",
                "string[]",
                "{text:string, verdict:\"pass\"|\"fail\", " ++
                    "evidence:{cmd:string}|{path:string, line:integer}}[]",
                "{criterion:integer|string, hint:string}[]",
                "string",
                "{item:string, evidence:string}[]",
                "string[]",
                "string",
            },
        },
    } } },
    .{ "edit", Arguments{ .variants = &.{
        .{
            .fields = &.{ "path", "file", "lines", "replace", "before", "after", "dry" },
            .required = &.{ "path", "lines" },
        },
        .{
            .fields = &.{ "path", "file", "line", "last", "before", "after", "replace", "dry" },
            .required = &.{ "path", "line" },
        },
        .{
            .fields = &.{ "path", "file", "edits", "dry" },
            .required = &.{ "path", "edits" },
        },
        .{
            .fields = &.{
                "mode", "glob", "paths", "qid", "find", "with", "regex", "kinds", "expect",
                "dry",
            },
            .required = &.{ "find", "with" },
        },
        .{
            .fields = &.{ "mode", "glob", "paths", "qid", "steps", "expect", "dry" },
            .required = &.{"steps"},
        },
    } } },
    .{ "gate", Arguments{ .variants = &.{
        .{
            .fields = &.{ "seconds", "wait", "job" },
            .required = &.{},
        },
    } } },
    .{ "grep", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "pattern", "patterns", "path",  "glob", "ext",     "regex", "literal",
                "case",    "count",    "limit", "max",  "context", "depth", "expand",
                "body",
            },
            .required = &.{},
        },
    } } },
    .{ "help", Arguments{ .variants = &.{
        .{
            .fields = &.{ "query", "kind", "limit" },
            .required = &.{"query"},
        },
    } } },
    .{ "http", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "url",         "method",              "headers",    "query",
                "body",        "json",                "body_kind",  "auth",
                "credentials", "credential_bindings", "timeout_ms", "max_response_bytes",
            },
            .required = &.{"url"},
        },
    } } },
    .{ "issue", Arguments{ .variants = &.{
        .{
            .fields = &.{ "number", "issue", "query", "state", "labels", "limit", "page", "repo" },
            .required = &.{},
        },
    } } },
    .{ "mark", Arguments{ .variants = &.{
        .{
            .fields = &.{"paths"},
            .required = &.{},
        },
    } } },
    .{ "pr", Arguments{ .variants = &.{
        .{
            .fields = &.{ "number", "pr", "query", "state", "limit", "page", "repo" },
            .required = &.{},
        },
    } } },
    .{ "read", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "path",      "paths",    "qid",     "offset",  "limit",   "whole",
                "lines",     "json",     "jsonl",   "tail",    "match",   "match_regex",
                "max_bytes", "region",   "symbol",  "symbols", "outline", "kinds",
                "body",      "skeleton", "callees", "callers", "full",
            },
            .required = &.{},
        },
    } } },
    .{ "recipe", Arguments{ .variants = &.{
        .{
            .fields = &.{ "name", "description", "body", "inputs", "args" },
            .required = &.{},
        },
    } } },
    .{ "recipe.list", Arguments{ .variants = &.{
        .{ .fields = &.{}, .required = &.{} },
    } } },
    .{ "recipe.save", Arguments{ .variants = &.{
        .{
            .fields = &.{ "name", "description", "body", "inputs" },
            .required = &.{ "name", "description", "body" },
        },
    } } },
    .{ "recipe.load", Arguments{ .variants = &.{
        .{
            .fields = &.{"name"},
            .required = &.{"name"},
        },
    } } },
    .{ "recipe.run", Arguments{ .variants = &.{
        .{
            .fields = &.{ "name", "args", "inputs" },
            .required = &.{"name"},
        },
    } } },
    .{ "request", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "text", "kind", "id", "state", "run", "rank", "done", "blocked", "decision",
            },
            .required = &.{},
        },
    } } },
    .{ "resume", Arguments{ .variants = &.{
        .{
            .fields = &.{ "run", "edit", "lines", "line", "last", "replace", "before", "after" },
            .required = &.{"run"},
        },
        .{
            .fields = &.{ "run", "code" },
            .required = &.{ "run", "code" },
        },
    } } },
    .{ "revert", Arguments{ .variants = &.{
        .{
            .fields = &.{ "mark", "always" },
            .required = &.{},
        },
    } } },
    .{ "skill", Arguments{ .variants = &.{
        .{
            .fields = &.{ "load", "drop", "select", "deselect" },
            .required = &.{},
        },
    } } },
    .{ "run", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "cmd",     "command",    "argv", "cwd",  "dir",  "env",
                "timeout", "background", "job",  "wait", "kill", "status_only",
            },
            .required = &.{},
        },
    } } },
    .{ "git", Arguments{ .variants = &.{
        .{ .fields = &.{ "history", "dir" }, .required = &.{"history"} },
        .{
            .fields = &.{
                "base",    "rev",   "range", "staged",  "show", "from",
                "dir",     "paths", "names", "hunks",   "log",  "files",
                "context", "blame", "audit", "symbols",
            },
            .required = &.{},
        },
    } } },
    .{ "headless", Arguments{ .variants = &.{
        .{
            .fields = &.{ "scripts", "seconds" },
            .required = &.{},
        },
    } } },
    .{ "lesson", Arguments{ .lenient = true, .variants = &.{
        .{
            .fields = &.{ "id", "topic", "title", "symptom", "problem", "cause", "fix", "rule", "cites", "files", "paths", "body", "verified" },
            .required = &.{},
        },
    } } },
    .{ "lessons", Arguments{ .lenient = true, .variants = &.{
        .{
            .fields = &.{ "about", "query", "q", "text", "file", "path", "symbol", "since", "topic", "limit", "id", "full", "items" },
            .required = &.{},
        },
    } } },
    .{ "msg", Arguments{ .variants = &.{
        .{
            .fields = &.{ "to", "text", "call", "reply", "urgent" },
            .required = &.{"text"},
        },
    } } },
    .{ "plan", Arguments{ .variants = &.{
        .{
            .fields = &.{ "title", "summary", "steps", "plan" },
            .required = &.{ "title", "steps" },
        },
        .{
            .fields = &.{ "step", "state", "brief", "who", "needs", "uses", "accept", "notes", "skills", "plan" },
            .required = &.{"step"},
        },
        .{
            .fields = &.{"plan"},
            .required = &.{},
        },
    } } },
    .{ "procs", Arguments{ .variants = &.{
        .{
            .fields = &.{ "match", "regex" },
            .required = &.{},
        },
    } } },
    .{ "query", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "from",       "db",       "path",     "paths",     "files",
                "glob",       "lang",     "where",    "select",    "group",
                "agg",        "having",   "order",    "limit",     "offset",
                "count",      "format",   "by",       "value",     "slice",
                "full",       "with",     "continue", "cursor",    "recall",
                "queries",    "id",       "match",    "pattern",   "inside",
                "not_inside", "contains", "literal",  "captures",  "of",
                "project",    "partial",  "rev",      "range",     "base",
                "staged",     "window",   "symbol",   "from_line", "to_line",
                "callee",     "tail",     "to",       "pipe",      "on",
                "keep",
            },
            .required = &.{"from"},
        },
        .{
            .fields = &.{
                "continue", "limit",   "offset", "where", "select",
                "order",    "format",  "full",   "slice", "by",
                "value",    "partial",
            },
            .required = &.{"continue"},
        },
        .{
            .fields = &.{"recall"},
            .required = &.{"recall"},
        },
        .{
            .fields = &.{
                "queries", "db",      "path",   "paths", "glob", "lang",
                "of",      "project", "format", "slice", "full", "partial",
            },
            .required = &.{"queries"},
        },
    } } },

    .{ "remove", Arguments{ .variants = &.{
        .{
            .fields = &.{ "caches", "dir" },
            .required = &.{},
        },
    } } },
    .{ "search", Arguments{ .lenient = true, .variants = &.{
        .{
            .fields = &.{ "query", "q", "text", "in", "limit", "k", "n" },
            .required = &.{},
        },
    } } },
    .{ "stacks", Arguments{ .variants = &.{
        .{
            .fields = &.{"pid"},
            .required = &.{"pid"},
        },
    } } },

    .{ "steps", Arguments{ .variants = &.{
        .{
            .fields = &.{ "seconds", "dir", "env", "keep_going", "wait" },
            .required = &.{},
        },
        .{
            .fields = &.{ "job", "wait" },
            .required = &.{"job"},
        },
        .{
            .fields = &.{ "seconds", "check", "fmt", "tests", "filters", "names", "packages", "base", "dir", "env", "keep_going", "wait" },
            .required = &.{},
        },
    } } },

    .{ "tests", Arguments{ .variants = &.{
        .{
            .fields = &.{ "packages", "names", "seconds" },
            .required = &.{},
        },
    } } },
    .{ "transcript", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "role", "tool", "grep", "from", "last", "limit", "project" },
            .required = &.{},
        },
    } } },
    .{ "agent.summarize", Arguments{ .variants = &.{
        .{
            .fields = &.{ "of", "scope", "since", "audience" },
            .required = &.{},
        },
    } } },
    .{ "agent.orchestrator", Arguments{ .variants = &.{
        .{
            .fields = &.{ "goal", "accept", "limits", "query", "query_skip" },
            .required = &.{ "goal", "accept" },
        },
    } } },
    .{ "agent.oracle", Arguments{ .variants = &.{
        .{
            .fields = &.{ "question", "handoff", "context", "model" },
            .required = &.{"question"},
        },
    } } },
    .{ "agent.status", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "ids",  "id",      "state",        "match",      "plan",
                "step", "merged",  "has_worktree", "has_branch", "older_than",
                "tree", "orphans", "leftovers",    "offset",
            },
            .required = &.{},
        },
    } } },
    .{ "subagent.code", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "accept",     "fix",     "issue",    "pr",
                "query",    "query_skip", "name",    "model",    "effort",
                "inline",   "worktree",   "lessons", "step",     "plan",
                "brief",    "group",      "policy",  "metadata", "request",
                "strategy",
            },
            .required = &.{ "task", "accept" },
        },
    } } },
    .{ "subagent.fix", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "accept",     "issue",   "pr",       "fix",
                "query",    "query_skip", "name",    "model",    "effort",
                "inline",   "worktree",   "lessons", "step",     "plan",
                "brief",    "group",      "policy",  "metadata", "request",
                "strategy",
            },
            .required = &.{ "task", "accept" },
        },
    } } },
    .{ "subagent.investigate", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",       "issue",   "pr",       "fix",     "query",
                "query_skip", "name",    "model",    "effort",  "inline",
                "worktree",   "lessons", "step",     "plan",    "brief",
                "group",      "policy",  "metadata", "request", "strategy",
            },
            .required = &.{"task"},
        },
    } } },
    .{ "subagent.design", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",    "query",    "query_skip", "name",    "model",
                "effort",  "inline",   "worktree",   "lessons", "step",
                "plan",    "brief",    "group",      "policy",  "metadata",
                "request", "strategy",
            },
            .required = &.{"task"},
        },
    } } },
    .{ "subagent.docs", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "accept",  "query",    "query_skip", "name",
                "model",    "effort",  "inline",   "worktree",   "lessons",
                "step",     "plan",    "brief",    "group",      "policy",
                "metadata", "request", "strategy",
            },
            .required = &.{ "task", "accept" },
        },
    } } },
    .{ "subagent.review", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "of",         "pr",      "issue",    "fix",
                "query",    "query_skip", "name",    "model",    "effort",
                "inline",   "worktree",   "lessons", "step",     "plan",
                "brief",    "group",      "policy",  "metadata", "request",
                "strategy",
            },
            .required = &.{ "task", "of" },
        },
    } } },
    .{ "subagent.eval", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "of",         "task",    "goal",     "accept", "checks", "query",
                "query_skip", "name",    "model",    "effort", "inline", "worktree",
                "lessons",    "step",    "plan",     "brief",  "group",  "policy",
                "metadata",   "request", "strategy",
            },
            .required = &.{"of"},
        },
    } } },
    .{ "subagent.summarize", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "of",    "task",   "audience", "scope",    "since",   "name",
                "model", "effort", "inline",   "lessons",  "step",    "plan",
                "brief", "group",  "policy",   "metadata", "request", "strategy",
            },
            .required = &.{"of"},
        },
        .{
            .fields = &.{
                "scope", "task",   "audience", "of",       "since",   "name",
                "model", "effort", "inline",   "lessons",  "step",    "plan",
                "brief", "group",  "policy",   "metadata", "request", "strategy",
            },
            .required = &.{"scope"},
        },
        .{
            .fields = &.{
                "task",  "of",     "audience", "scope",    "since",   "name",
                "model", "effort", "inline",   "lessons",  "step",    "plan",
                "brief", "group",  "policy",   "metadata", "request", "strategy",
            },
            .required = &.{"task"},
        },
    } } },
    .{ "subagent.specialist", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "name",     "task",    "specialist", "query",    "query_skip",
                "model",    "effort",  "inline",     "worktree", "lessons",
                "step",     "plan",    "brief",      "group",    "policy",
                "metadata", "request", "strategy",
            },
            .required = &.{ "name", "task" },
        },
    } } },
    .{ "subagent.list", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "ids",  "id",      "state",        "match",      "plan",
                "step", "merged",  "has_worktree", "has_branch", "older_than",
                "tree", "orphans", "leftovers",    "offset",
            },
            .required = &.{},
        },
    } } },
    .{ "subagent.msg", Arguments{ .variants = &.{
        .{
            .fields = &.{ "to", "text", "call", "reply", "urgent" },
            .required = &.{"text"},
        },
    } } },
    .{ "subagent.cancel", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "force", "reason" },
            .required = &.{"id"},
        },
    } } },
    .{ "subagent.status", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "activity", "brief", "minutes" },
            .required = &.{},
        },
    } } },
    .{ "subagent.handoff", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "model", "effort", "limit", "give", "restart", "text", "name" },
            .required = &.{},
        },
    } } },
    .{ "subagent.cleanup", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "ids",          "id",         "filters",    "state",
                "match",        "plan",       "step",       "merged",
                "has_worktree", "has_branch", "older_than", "tree",
                "orphans",      "leftovers",  "dry",        "expect",
                "discard",
            },
            .required = &.{},
        },
    } } },
    .{ "subagent.wait", Arguments{ .variants = &.{
        .{
            .fields = &.{ "ids", "mail", "seconds" },
            .required = &.{},
        },
    } } },
    .{ "wait", Arguments{ .variants = &.{
        .{
            .fields = &.{ "ids", "mail", "seconds", "call", "timeout", "for", "arg" },
            .required = &.{},
        },
    } } },
    .{ "wait_for", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "path",  "command",  "pid",          "job",
                "match", "regex",    "seconds",      "every",
                "fail",  "progress", "idle_seconds", "max_seconds",
            },
            .required = &.{},
        },
    } } },

    .{ "workflow", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "action", "code", "name", "args", "inline", "idempotency_key", "source_revision",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "action", "path", "name", "args", "inline", "idempotency_key", "source_revision",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{
                "action", "name", "args", "inline", "idempotency_key", "source_revision",
            },
            .required = &.{"name"},
        },
        .{
            .fields = &.{ "action", "ref", "run" },
            .required = &.{"ref"},
        },
    } } },
    .{ "workflow.start", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "code", "name", "args", "inline", "idempotency_key", "source_revision",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "path", "name", "args", "inline", "idempotency_key", "source_revision",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{ "name", "args", "inline", "idempotency_key", "source_revision" },
            .required = &.{"name"},
        },
    } } },
    .{ "workflow.run", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "code", "name", "args", "inline", "idempotency_key", "source_revision",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "path", "name", "args", "inline", "idempotency_key", "source_revision",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{ "name", "args", "inline", "idempotency_key", "source_revision" },
            .required = &.{"name"},
        },
    } } },
    .{ "workflow.resume", Arguments{ .variants = &.{
        .{
            .fields = &.{ "ref", "run", "id" },
            .required = &.{},
        },
    } } },
    .{ "workflow.patch", Arguments{ .variants = &.{
        .{
            .fields = &.{ "run", "ref", "id", "code" },
            .required = &.{"code"},
        },
    } } },
    .{ "stat", Arguments{ .variants = &.{
        .{
            .fields = &.{"path"},
            .required = &.{"path"},
        },
    } } },
    .{ "disk_free", Arguments{ .variants = &.{
        .{
            .fields = &.{"path"},
            .required = &.{},
        },
    } } },
});

// Return descriptions are JSON data so contract() can expose the same lists to Lua.
pub const RETURNS = std.StaticStringMap([]const u8).initComptime(.{
    .{
        "check",
        \\[
        \\    {"mode":"values","shape":"values","values":[{"name":"ok","type":"boolean"},{"name":"report","type":"string"},{"item":{"optional":["col","symbol","symbol_kind","signature","source"],"required":["path","line","severity","message"]},"name":"items","type":"table[]"}],"when":"always"}
        \\]
    },
    .{
        "done",
        "[{\"mode\":\"data\",\"optional\":[\"summary_cut\"]," ++
            "\"required\":[\"status\",\"summary\"," ++
            "\"checks\",\"issues\",\"not_checked\",\"sha\",\"branch\",\"base\",\"ahead\"," ++
            "\"dirty\",\"no_changes\",\"at\",\"line\",\"red_green\",\"kind\",\"result\"]," ++
            "\"shape\":\"table\",\"when\":\"always\",\"note\":" ++
            "\"red_green: list of test names string[] or {name, package?}[]; record a red run " ++
            "by running tests{} before the fix so the test fails, then after the fix so it " ++
            "passes at HEAD (or pass red_green_verify=true to verify at merge base and HEAD)." ++
            "\\nExamples:\\n  -- code pass: done{status=\\\"pass\\\", summary=\\\"added X\\\", " ++
            "checks={{cmd=\\\"zig build check -Dui=none\\\", exit=0}}}\\n" ++
            "  -- fix pass: done{status=\\\"pass\\\", summary=\\\"fixed off-by-one\\\", " ++
            "cause=\\\"loop ended at len-1\\\", red_green={\\\"parse handles empty\\\"}, " ++
            "checks=\\\"from_run\\\"}\\n" ++
            "  -- issues: done{status=\\\"issues\\\", " ++
            "summary=\\\"server fixed; gui unchecked\\\", " ++
            "issues={\\\"gui test not run\\\"}, not_checked={\\\"zig build gui_test\\\"}}\"}]",
    },
    .{
        "edit",
        "[{\"mode\":\"data\",\"optional\":[\"ok\",\"files_changed\",\"edits_applied\"," ++
            "\"changed_paths\",\"mode\"],\"required\":[\"text\"],\"shape\":\"table\"," ++
            "\"when\":\"always\"}]",
    },
    .{
        "git",
        \\[
        \\    {"mode":"text","shape":"string","when":"default"},
        \\    {"mode":"data","optional":["branch","head","upstream","base","fork","ahead","behind","rev","message","status","log","diff","check","hunks","blame","show","symbols","audit","history"],"required":["text"],"shape":"table","when":"structured=true"}
        \\]
    },
    .{
        "grep",
        \\[
        \\    {"mode":"data","optional":["groups","qid","total","truncated"],"required":["rows","paths","mode","text"],"shape":"table","when":"default (without context, expand, or body)"},
        \\    {"mode":"text","shape":"string","when":"with context, expand, or body"},
        \\    {"item":{"optional":["col","symbol","kind","last","def","before","after"],"required":["path","line","text"]},"mode":"lines","optional":["total","paths","note"],"required":["items","truncated"],"shape":"table","when":"structured=true"},
        \\    {"item":{"optional":["line","label","signature","parent","depth","path","text"],"required":["name","kind","first","last"]},"mode":"bodies","optional":["more","outside","note"],"required":["items"],"shape":"table","when":"structured=true with body=true"}
        \\]
    },

    .{
        "pick",
        \\[
        \\    {"mode":"data","optional":["total","path"],"required":["items","shown","truncated","text"],"shape":"table","when":"always"}
        \\]
    },
    .{
        "query",
        "[{\"mode\":\"data\",\"optional\":[\"qid\",\"issues\",\"partial\",\"truncated\"," ++
            "\"groups\",\"values\",\"map\",\"summary\",\"results\"]," ++
            "\"required\":[\"rows\",\"count\",\"more\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "read",
        \\[
        \\    {"mode":"text","shape":"string","when":"default (plain page/symbol/outline)"},
        \\    {"mode":"unified","optional":["content","lines","data","json","rows","paths","entries"],"required":["mode","truncated","text"],"shape":"table","when":"unified options (whole, lines, json, jsonl, tail, match, paths, qid, region table)"},
        \\    {"mode":"lines","optional":["total","next","note"],"required":["path","first","last","lines"],"shape":"table","when":"structured=true without symbol, symbols, kinds, body, outline or region"},
        \\    {"item":{"optional":["line","label","signature","parent","depth","path","text"],"required":["name","kind","first","last"]},"mode":"definitions","optional":["note"],"required":["path","items"],"shape":"table","when":"structured=true with symbol, outline or region"},
        \\    {"item":{"optional":["line","label","signature","parent","depth","path","text"],"required":["name","kind","first","last"]},"mode":"bodies","optional":["more","ambiguous","missing","note"],"required":["path","items"],"shape":"table","when":"structured=true with symbols, or kinds and body=true"}
        \\]
    },
    .{
        "run",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"default\"}," ++
            "{\"mode\":\"run\",\"optional\":[\"tail\",\"killed\",\"spill\",\"job\"," ++
            "\"state\"],\"required\":[\"text\",\"ok\",\"exit\",\"ms\",\"timed_out\"," ++
            "\"lines\",\"bytes\",\"metadata\"],\"shape\":\"table\",\"when\":\"structured=true\"}]",
    },
    .{
        "tests",
        \\[
        \\    {"mode":"report","optional":["kind","log","ms","error","stack","results","uncounted","ran","cached_tests"],"required":["ok","passed","failed","skipped","cached","timed_out","exit_code","exit","failures","leaks","text"],"shape":"table","when":"always"}
        \\]
    },
    .{
        "subagent.wait",
        \\[
        \\    {"mode":"map","optional":["phase","reason","next","since","verdict","verdict_by","report","result"],"required":["id","state","status","text"],"shape":"map","when":"always"}
        \\]
    },

    .{
        "workflow",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.start",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.run",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.resume",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.patch",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "http",
        "[{\"mode\":\"data\",\"optional\":[\"json\",\"truncated\",\"redacted\"]," ++
            "\"required\":[\"ok\",\"status\",\"headers\",\"body\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "help",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "pr",
        "[{\"mode\":\"data\",\"optional\":[\"number\",\"title\",\"state\",\"url\",\"items\"," ++
            "\"files\",\"checks\",\"comments\",\"diff\",\"sha\",\"merged\"]," ++
            "\"required\":[\"ok\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "issue",
        "[{\"mode\":\"data\",\"optional\":[\"number\",\"title\",\"state\",\"url\",\"items\"," ++
            "\"labels\",\"comments\"],\"required\":[\"ok\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "recipe",
        "[{\"mode\":\"data\",\"optional\":[\"items\",\"name\",\"path\",\"body\"]," ++
            "\"required\":[\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "recipe.list",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"items\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "recipe.save",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"name\",\"path\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "recipe.load",
        "[{\"mode\":\"data\",\"optional\":[\"inputs\"],\"required\":[\"name\"," ++
            "\"description\",\"body\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "recipe.run",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "continue",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "resume",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "mark",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "revert",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"reverted\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "transcript",
        "[{\"mode\":\"data\",\"optional\":[\"source\"],\"required\":[\"items\",\"more\"," ++
            "\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "msg",
        "[{\"mode\":\"data\",\"optional\":[\"resumed\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.msg",
        "[{\"mode\":\"data\",\"optional\":[\"resumed\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.code",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.fix",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.investigate",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.design",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.docs",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.review",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.eval",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.summarize",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.specialist",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.list",
        "[{\"mode\":\"values\",\"shape\":\"values\",\"values\":[" ++
            "{\"name\":\"rows\",\"type\":\"table[]\"},{\"name\":\"text\",\"type\":\"string\"}]," ++
            "\"when\":\"always\"}]",
    },
    .{
        "subagent.status",
        "[{\"mode\":\"data\",\"optional\":[\"id\",\"state\",\"phase\"]," ++
            "\"required\":[\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.cancel",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.handoff",
        "[{\"mode\":\"data\",\"optional\":[\"run\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "subagent.cleanup",
        "[{\"mode\":\"data\",\"optional\":[\"runs\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "agent.summarize",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"role\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "agent.orchestrator",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"run\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "agent.oracle",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "agent.status",
        "[{\"mode\":\"values\",\"shape\":\"values\",\"values\":[" ++
            "{\"name\":\"rows\",\"type\":\"table[]\"},{\"name\":\"text\",\"type\":\"string\"}]," ++
            "\"when\":\"always\"}]",
    },
    .{
        "decide",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"plan\",\"decision\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "backlog",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"id\",\"state\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "branch",
        "[{\"mode\":\"data\",\"optional\":[\"run\",\"disposition\",\"pruned\",\"count\"]," ++
            "\"required\":[\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "request",
        "[{\"mode\":\"data\",\"optional\":[\"run\",\"rank\",\"decision\"]," ++
            "\"required\":[\"id\",\"kind\",\"state\",\"text\"],\"shape\":\"table\"," ++
            "\"when\":\"always\"}]",
    },
    .{
        "commitment",
        "[{\"mode\":\"data\",\"optional\":[\"id\",\"state\",\"parts\",\"ok\"]," ++
            "\"required\":[\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "skill",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "stat",
        "[{\"mode\":\"data\",\"optional\":[\"kind\",\"size\",\"mtime_ns\"]," ++
            "\"required\":[\"path\",\"exists\",\"is_dir\",\"is_file\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "disk_free",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"path\",\"free_bytes\"," ++
            "\"total_bytes\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
});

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
    .{ "read", "text(read{path=\"src/main.zig\", limit=80})" },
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
pub const ARGS_OF = std.StaticStringMap([]const u8).initComptime(.{.{ "check", "check" }});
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
pub const TOOL_RETURNS_JSON =
    "[{\"mode\":\"text\",\"when\":\"default\",\"shape\":\"string\"},{\"mode\":\"data\",\"when\":\"structured=true\",\"shape\":\"table\",\"required\":[\"text\"],\"optional\":[\"metadata\",\"navigation\"]}]";
pub const UNKNOWN_RETURNS_JSON =
    "[{\"unknown\":true}]";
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
