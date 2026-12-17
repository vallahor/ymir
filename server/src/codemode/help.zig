//! Discovery data is independent of the argument checks in helpers.SPECS.
//! Text and argument order follow src/cm_lib/help.odin in the codemode reference.
const std = @import("std");
const prompts = @import("../prompts/codemode.zig");
const topics = @import("../prompts/topics.zig");
const policy_layers = @import("../policy/layers.zig");

pub const Capability = policy_layers.Capability;
pub const CapabilitySet = policy_layers.CapabilitySet;

/// Closed classification for codemode global, dotted namespace, or topic root names
/// governed by access-policy projection.
pub const NameTarget = union(enum) {
    capability: Capability,
    help,
};

/// Classifies a codemode global, dotted namespace helper, or topic name at the string boundary.
pub fn classify_name(name: []const u8) ?NameTarget {
    const trimmed = std.mem.trim(u8, name, " \t");
    if (trimmed.len == 0) return null;
    const root = if (std.mem.findScalar(u8, trimmed, '.')) |dot| trimmed[0..dot] else trimmed;
    const Root = enum { http, run, procs, edit, write, git, subagent, workflow, mcp, help };
    return switch (std.meta.stringToEnum(Root, root) orelse return null) {
        .http => .{ .capability = .http },
        .run, .procs => .{ .capability = .shell },
        .edit, .write => .{ .capability = .write },
        .git => .{ .capability = .git },
        .subagent, .workflow => .{ .capability = .subagent },
        .mcp => .{ .capability = .mcp },
        .help => .help,
    };
}

/// Maps a codemode global, dotted namespace helper, or topic name to its governing access
/// capability, or `null` when not restricted by any capability.
pub fn capability_for_name(name: []const u8) ?Capability {
    return switch (classify_name(name) orelse return null) {
        .capability => |cap| cap,
        .help => null,
    };
}

pub fn is_name_disabled(name: []const u8, disabled_caps: CapabilitySet) bool {
    if (disabled_caps.count() == 0) return false;
    const cap = capability_for_name(name) orelse return false;
    return disabled_caps.contains(cap);
}

/// Crisp policy error returned when a script invokes a global disabled by active access policy.
pub fn refusal_message(
    arena: std.mem.Allocator,
    name: []const u8,
    cap: Capability,
) std.mem.Allocator.Error![]const u8 {
    return arena.print(
        "{s} is disabled by active access policy (capability: {s})",
        .{ name, cap.name() },
    );
}

/// Crisp policy error returned when a script requests a disabled topic via `help{load=...}`.
pub fn topic_refusal_message(
    arena: std.mem.Allocator,
    topic: []const u8,
    cap: Capability,
) std.mem.Allocator.Error![]const u8 {
    return arena.print(
        "help: topic \"{s}\" is disabled by active access policy (capability: {s})",
        .{ topic, cap.name() },
    );
}

pub const SIGNATURES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "subagent", "subagent.code{} | .fix{} | .investigate{} | .design{} | .docs{} | " ++
        ".review{of=} | .eval{of=} | .summarize{of=, since?} | .specialist{name=} | " ++
        ".orchestrator{task} -> {run:string, role:string, text}: starts a " ++
        "subagent with role derived from the verb " ++
        "(request=N puts backlog request row N in the lane, and the lane's merge closes it). " ++
        "Management: subagent.list{}, .status{id?, activity?, brief?, minutes?}, " ++
        ".msg{}, .cancel{id}, .wait{ids}, .handoff{id, model?|effort?|limit?|give?|restart?}, " ++
        ".cleanup{ids?|filters?, dry?, expect?, discard?}." },
    .{ "subagent.code", "subagent.code{task?:string, accept?:string[], fix?:string, " ++
        "issue?:string, pr?:string, query?:table | query_skip?:string, name?:string, " ++
        "model?:string, effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", worktree?:boolean, " ++
        "lessons?:boolean, step?:integer, plan?:integer, brief?:string, group?:string, " ++
        "policy?:table, metadata?:table, request?:integer, " ++
        "strategy?:\"one_for_all\"|\"rest_for_one\"} -> {run:string, role:string, text}: " ++
        "starts a code subagent." },
    .{ "subagent.fix", "subagent.fix{task?:string, accept?:string[], issue?:string, " ++
        "pr?:string, fix?:string, query?:table | query_skip?:string, name?:string, " ++
        "model?:string, effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", worktree?:boolean, " ++
        "lessons?:boolean, step?:integer, plan?:integer, brief?:string, group?:string, " ++
        "policy?:table, metadata?:table, request?:integer, " ++
        "strategy?:\"one_for_all\"|\"rest_for_one\"} -> {run:string, role:string, text}: " ++
        "starts a fix subagent." },
    .{ "subagent.investigate", "subagent.investigate{task?:string, issue?:string, pr?:string, " ++
        "fix?:string, query?:table | query_skip?:string, name?:string, model?:string, " ++
        "effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:\"one_for_all\"|\"rest_for_one\"} -> " ++
        "{run:string, role:string, text}: starts an investigate subagent." },
    .{ "subagent.design", "subagent.design{task:string, query?:table | query_skip?:string, " ++
        "name?:string, model?:string, effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", " ++
        "worktree?:boolean, lessons?:boolean, step?:integer, plan?:integer, brief?:string, " ++
        "group?:string, policy?:table, metadata?:table, request?:integer, " ++
        "strategy?:\"one_for_all\"|\"rest_for_one\"} -> {run:string, role:string, text}: " ++
        "starts a design subagent." },
    .{ "subagent.docs", "subagent.docs{task:string, accept:string[], query?:table | " ++
        "query_skip?:string, name?:string, model?:string, " ++
        "effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:\"one_for_all\"|\"rest_for_one\"} -> " ++
        "{run:string, role:string, text}: starts a docs subagent." },
    .{ "subagent.review", "subagent.review{task:string, of?:string, pr?:string, " ++
        "issue?:string, fix?:string, query?:table | query_skip?:string, name?:string, " ++
        "model?:string, effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", worktree?:boolean, " ++
        "lessons?:boolean, step?:integer, plan?:integer, brief?:string, group?:string, " ++
        "policy?:table, metadata?:table, request?:integer, " ++
        "strategy?:\"one_for_all\"|\"rest_for_one\"} -> {run:string, role:string, text}: " ++
        "starts a reviewer subagent for finished child `of` (never self)." },
    .{ "subagent.eval", "subagent.eval{of:string, task?:string, goal?:string, " ++
        "accept?:string[], checks?:string[], query?:table | query_skip?:string, " ++
        "name?:string, model?:string, effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", " ++
        "worktree?:boolean, lessons?:boolean, step?:integer, plan?:integer, brief?:string, " ++
        "group?:string, policy?:table, metadata?:table, request?:integer, " ++
        "strategy?:\"one_for_all\"|\"rest_for_one\"} -> {run:string, role:string, text}: " ++
        "starts an evaluation reviewer for `of`." },
    .{ "subagent.summarize", "subagent.summarize{of?:string, scope?:\"session\"|\"project\", " ++
        "task?:string, audience?:\"user\"|\"agent\", since?:cursor|ms, name?:string, " ++
        "model?:string, effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:\"one_for_all\"|\"rest_for_one\"} -> " ++
        "{run:string, role:string, text}: starts a read-only summarize subagent." },
    .{ "subagent.specialist", "subagent.specialist{name:string, task:string, " ++
        "specialist?:string, query?:table | query_skip?:string, model?:string, " ++
        "effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:\"one_for_all\"|\"rest_for_one\"} -> " ++
        "{run:string, role:string, text}: starts a named specialist subagent." },
    .{ "subagent.orchestrator", "subagent.orchestrator{task?:string, goal?:string, " ++
        "accept?:string[], query?:table | query_skip?:string, name?:string, model?:string, " ++
        "effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", worktree?:boolean, lessons?:boolean, " ++
        "step?:integer, plan?:integer, brief?:string, group?:string, policy?:table, " ++
        "metadata?:table, request?:integer, strategy?:\"one_for_all\"|\"rest_for_one\"} -> " ++
        "{run:string, role:string, text}: starts an orchestrator run." },
    .{ "subagent.list", "subagent.list{ids?:string[], " ++
        "state?:\"queued\"|\"running\"|\"sleeping\"|\"done\"|\"failed\"|\"cancelled\"|\"died\"|" ++
        "\"live\"|\"ended\", match?:string, plan?:integer, step?:integer, merged?:boolean, " ++
        "has_worktree?:boolean, has_branch?:boolean, older_than?:string, tree?:boolean, " ++
        "orphans?:boolean, leftovers?:boolean, offset?:integer, limit?:integer} -> 2 values: " ++
        "rows, text: lists subagents." },
    .{ "subagent.msg", "subagent.msg{to?:string (default: your parent), text:string, " ++
        "call?:boolean, reply?:integer, urgent?:boolean} -> {resumed?:string, text}: " ++
        "alias for msg{}; to an ended child resumes it with text." },
    .{ "subagent.cancel", "subagent.cancel{id:string, force?:boolean, reason?:string} -> " ++
        "{text}: cancels a running subagent (bare call auto-outputs receipt)." },
    .{ "subagent.status", "subagent.status{id?:string, activity?:boolean, brief?:boolean, " ++
        "minutes?:number (20)} -> {..., text}: returns status of `id`, or live progress when " ++
        "`id` is omitted or `activity=true` (optional `id`, `minutes`); " ++
        "`brief=true` returns the run's brief/task and later messages (requires `id`)." },
    .{ "subagent.handoff", "subagent.handoff{id?:string, name?:string, model?:string, " ++
        "effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", limit?:integer, give?:string, " ++
        "restart?:boolean|string, text?:string} -> {run, text} | {text}: read form (only `id`) " ++
        "returns the deterministic handoff packet; write forms rename or apply model/effort, " ++
        "tree slot limit (main only), give, or restart/resume." },
    .{ "subagent.cleanup", "subagent.cleanup{ids?:string[] | filters?:table, dry?:boolean, " ++
        "expect?:integer, discard?:boolean} -> {runs, text}: routes to worktree housekeeping; " ++
        "dry=true lists without deleting; expect=N mismatch deletes nothing and reports the " ++
        "count; unmerged commits or dirty source need discard=true." },
    .{ "subagent.wait", "subagent.wait{ids:string[], mail?:boolean, seconds?:number} -> " ++
        "{[id]={id, state, phase, reason, next?, since, report?, verdict?, verdict_by?, " ++
        "result?, text}, notice?, woke_by?, mail?}: waits until any listed subagent finishes " ++
        "(untimed, default 30, max 120); mail=true also wakes on mail." },
    .{ "agent", "agent.status{} -> 2 values: rows, text: subagent.list{} for your " ++
        "subagents; read only, starts nothing." },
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
        "verdict?:\"approve\"|\"changes\"|\"pass\"|\"fail\", " ++
        "blockers?:{path:string, line:integer, why:string}[], " ++
        "notes?:{text:string, owner:string}[], " ++
        "criteria?:{text:string, verdict:\"pass\"|\"fail\"|\"unverified\", " ++
        "evidence?:{cmd:string, exit?:integer, log?:string}|{path:string, line:integer}}[], " ++
        "rework?:{criterion:string, hint:string}[], doing?:string, " ++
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
        "  -- review: done{status=\"pass\", verdict=\"changes\", summary=\"1 blocker\", " ++
        "blockers={{path=\"src/a.zig\", line=12, why=\"null deref\"}}, " ++
        "notes={{text=\"clean split\", owner=\"reviewer\"}}}\n" ++
        "  -- eval: done{status=\"pass\", verdict=\"pass\", summary=\"verified\", " ++
        "criteria={{text=\"checks pass\", verdict=\"pass\", " ++
        "evidence={cmd=\"zig build check\"}}}}\n" ++
        "  -- issues: done{status=\"issues\", summary=\"server fixed; gui unchecked\", " ++
        "issues={\"gui test not run\"}, not_checked={\"zig build gui_test\"}}" },
    .{ "msg", "msg{to?:string (default: your parent), text:string, call?:boolean, reply?:integer, " ++
        "urgent?:boolean} -> {resumed?:string, text}: to an ended child of yours resumes it " ++
        "with the text (resumed is its id; bare call auto-outputs receipt)." },
    .{ "wait", "wait{mail=true, seconds?:number, call?:integer} -> {woke:boolean, text, " ++
        "why?, outcome?} (always a table; bare wait{mail=true} auto-outputs mail or " ++
        "timeout reason; untimed, default 30, max 120); call=N: only the answer to your call #N. " ++
        "wait{seconds=N} with no ids waits for mail too. To wait for subagents, use " ++
        "subagent.wait{ids={...}, seconds?}; runs= is a field of the wait{} of workflow code " ++
        "only. A job or a log: wait_for{job=...}." },
    .{ "changes", "changes{since?:cursor|ms, limit?:integer (max 50)} -> " ++
        "{items, cursor, cut, text}: commits, ended child runs, mail and checks in your " ++
        "subtree since your cursor, oldest first. Default calls advance the stored cursor " ++
        "when returned; since= (\"<at>:<kind>:<id>\" or ms integer) peeks and replays a " ++
        "page without saving the cursor. When cut=true, call changes{} again to continue." },
    .{ "claim", "claim{paths:string[], priority?:integer} -> true; a busy path raises its \"busy: " ++
        "...\" line, so the edit after it never runs." },
    .{ "check", "check{paths?:string[]} -> {ok, report, items, text} (text-printable): " ++
        "ok:boolean (true when clean), report/text:string, items:{path, line, " ++
        "col?, severity, message, symbol?, symbol_kind?, signature?, source?}[] (symbol: the " ++
        "enclosing definition of an error; source: the checker); " ++
        "diagnostics do not raise." },

    .{ "decision", "decision{what:string, why:string, evidence:string (commit sha, file:line, " ++
        "doc path, bench row or URL), result?:string, step?:integer, plan?:integer} -> 2 " ++
        "values, " ++
        "not a table: local id, out = decision{...} (bare call auto-outputs receipt). " ++
        "id:integer, out:string. decision{id=N, result=\"kept\"|\"reverted in <sha>\"} sets the " ++
        "result later; refusal raises. Shown by plan show, found by search{}." },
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
        "Legacy path/command/pid polling stays compatible. With job: omitting match waits for " ++
        "the job to exit; bounded 64 KiB log window; native failure wins marker; exit without " ++
        "marker ends promptly; only increasing task counters permit bounded extension. " ++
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
    .{ "remove", "remove{caches?={\".zig-cache\",\"zig-out\"}, dir?} -> result: deletes " ++
        "build cache folders only (.zig-cache, zig-out, zig-pkg); never other files." },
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
    .{ "git", "git{args=string[] (the git command line, the subcommand first), dir?:string} " ++
        "or the short form git{\"status\", \"--short\", dir?} -> {ok:boolean, exit:integer, " ++
        "text, stdout, stderr, truncated?}: git with this argv and no shell, under the access " ++
        "policy; a write or a remote call runs in script order. A failed git (exit not 0) " ++
        "fails the script as a failed run{} does; expect=\"any\" returns {ok=false, text} and " ++
        "the script goes on; pcall(git, {...}) takes a refusal. Examples: git{\"add\", \"-A\"}; " ++
        "git{\"commit\", \"-m\", \"Fix the parser\"}; git{\"mv\", \"a.zig\", \"b.zig\"}; " ++
        "git{\"rm\", \"old.zig\"}; git{args={\"log\", \"--oneline\", \"-n\", \"5\"}, " ++
        "dir=\"sub/repo\"}. git has no verb methods.\n" ++
        "Report form: git{base?:ref, rev?:ref, range?:\"A..B\", staged?:boolean, dir?:string, " ++
        "paths?:string[], names?:string[], hunks?:boolean, log?:integer (5), files?:boolean, " ++
        "context?:integer (3), audit?:boolean} -> {ok, exit, text, stdout, stderr, ...}: branch, " ++
        "status, log, diff stat, diff --check, hunks (staged=true: index-only git diff --cached; " ++
        "hunks=true: patches; paths={\"src/a.c\"} scopes it). show=\"REV:PATH\" (from?:integer, " ++
        "symbols?:boolean); blame={path, from?, to?}|{path, symbol}; history={path, symbol, n?}." },
    .{ "search", "search{query:string (q=, text=), [\"in\"]?|scope?:\"lessons\"|\"plans\"|" ++
        "\"reports\" or a list (all; in is a Lua keyword: write [\"in\"]= or scope=), " ++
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
        "captures | nil; re.find_all(s, re, flags?) -> list (string per match/1st group, or " ++
        "table of groups when >=2); re.gmatch(s, re, flags?) -> iterator; re.gsub(s, re, repl, " ++
        "n?, flags?) -> string, count (repl: string with %0-%9, table or function). Regex: \\d " ++
        "\\w \\s \\b . [a-z] (...) (?:...) * + ? {n,m} *? | ^ $; no backreferences or " ++
        "lookaround; match the neighbour too and put it back from a group: (?<=_)x -> (_)x " ++
        "with %1y; x(?=_) -> x(_) with y%1; (?<![A-Za-z])x -> ([^A-Za-z])x with %1y (or \\bx " ++
        "when a word edge is enough); at most 9 groups. flags: i (ignore case), m (^ and $ at " ++
        "line bounds), x (ignore spaces). Linear time. string.find/match/gmatch/gsub: Lua " ++
        "patterns." },
    .{ "fmt", "fmt(format, ...) -> string; string.format is the same: %s %d %i %f %g %e %x %X %o " ++
        "%c %q %%, with flags, width and precision; %v is %s of any value (a table as JSON)." },
    .{ "filter", "filter(list|str, pred:table|string|function) -> list: the items (or lines " ++
        "of a string / text tool result) that a match pattern {k=v|op, ...} or operator table " ++
        "{contains|prefix|starts_with|suffix|ends_with|match|ne|lt|le|lte|gt|ge|gte|in|one_of|" ++
        "any_of|not_in=...} matches, that have a truthy field \"key\" (\"a.b\" is a nested " ++
        "path), or that fn(item, i) accepts. Unknown ops throw. Pure; nil gives {}." },
    .{ "map", "map(list, key_or_fn:string|function) -> list: item[key] (\"a.b\" is a nested " ++
        "path) or fn(item, i) of each item; a nil result is left out. Pure; a nil list gives " ++
        "{}; a tool result is its rows, items or lines list." },
    .{ "flat_map", "flat_map(list, key_or_fn?:string|function) -> list: as map, with each list " ++
        "or tool-result rows/items/lines spliced in (omitting key_or_fn flattens one level); " ++
        "a plain table with fields and no item 1 is appended whole, empty/nil adds nothing." },
    .{ "count", "count(text:string, pattern:string) -> integer: the matches of a Lua pattern " ++
        "(literal when it has no magic character) | count(list, pred:table|string|function) " ++
        "-> the items filter(list, pred) keeps | count(t) -> #t, or the entries of a table " ++
        "with no item 1. count(nil) is 0. A tool result (read{}, grep{}, query{}) with a " ++
        "string counts that pattern in its text: count(read{path=p}, \"TODO\"); with no " ++
        "pred, {k=v} or fn it is its rows, items or lines list: count(query{...}, " ++
        "{kind=\"fn\"}). A string is a field test (truthy item[key], \"a.b\" is a nested " ++
        "path) only on a plain list: count(r.rows, \"error\"). plain?:boolean (the 3rd " ++
        "argument) true counts the pattern as literal text: count(s, \"a.b\", true)." },
    .{ "count_by", "count_by(list, key_or_fn?:string|function, top?:integer) -> list of " ++
        "{key, count}: frequency table sorted by count descending (ties keep first-seen order), " ++
        "optionally limited to top rows. Pure; nil gives {}; tool results unwrap." },
    .{ "uniq", "uniq(list, key_or_fn?:string|function) -> list: the first item of each " ++
        "distinct value (or item[key], or fn(item, i)), in the order of the input; an item " ++
        "with a nil key is left out." },
    .{ "group_by", "group_by(list, key_or_fn?:string|function) -> table: each group key to the " ++
        "list of its items, groups in the order of their first item. A key is a string; a " ++
        "number or boolean key becomes its text; an item with a nil key is left out. With " ++
        "no key, group_by(xs) groups by the item." },
    .{ "sort_by", "sort_by(list, key_or_fn?:string|function, order?:\"asc\"|\"desc\"|boolean) " ++
        "-> list: a new list in the order of item[key], fn(item, i) or the item itself; " ++
        "\"desc\" or true is descending. Numbers come before strings, a nil key is last, equal " ++
        "keys keep the order of the input." },
    .{ "take", "take(list|str, n:integer, offset?:integer (1)) -> list: first n items/lines " ++
        "starting at offset, or last -n when n < 0. Pure; nil gives {}; tool results unwrap." },
    .{ "sum", "sum(list, key_or_fn?:string|function) -> number: sums numbers (or item[key], " ++
        "or fn(item, i)), skipping nil. Pure; nil/empty gives 0; tool results unwrap." },
    .{ "stats", "stats(list, key_or_fn?:string|function) -> {count, sum, min?, max?, avg?}: " ++
        "single-pass numeric summary ({count=0, sum=0} when empty). Pure; tool results unwrap." },
    .{ "first", "first(list, pred?:table|string|function) -> item|nil: first non-nil item, " ++
        "or first item matching pred (same forms as filter). Pure; nil gives nil." },
    .{ "index_by", "index_by(list, key_or_fn:string|function) -> table: lookup map " ++
        "{[key] = item} (last wins; nil/NaN keys skipped). Pure; nil gives {}." },
    .{ "partition", "partition(list, pred?:table|string|function) -> {ok=list, err=list}: " ++
        "without pred, splits try(...) failure tables (item.ok == false) into err and everything " ++
        "else into ok; with pred (same forms as filter), splits matches into ok and rest into " ++
        "err. Pure; nil gives {ok={}, err={}}." },
    .{ "or_else", "or_else(val, fallback_or_fn) -> val|fallback: returns val unless val is nil " ++
        "or a failure table (val.ok == false); otherwise returns fallback (or calls fallback(val) " ++
        "when fallback is a function). Chains as r:or_else(fallback)." },
    .{ "retry", "retry{attempts:integer (1..10), fn:function(attempt), delay_ms?:integer (0..5000)} " ++
        "-> result: calls fn(attempt) up to attempts times, retrying when fn throws or returns a " ++
        "table with ok == false. Returns first non-failure result, final ok == false table, or " ++
        "rethrows final error." },
    .{ "keys", "keys(t:table) -> list: the keys of t, numbers in rising order, then strings in " ++
        "byte order, then any other key. keys(nil) is {}." },
    .{ "values", "values(t:table) -> list: the values of t in deterministic keys(t) order. " ++
        "values(nil) is {}." },
    .{ "split", "split(text:string, sep?:string (\"\\n\")) -> list: the parts of text between " ++
        "each literal sep; 2 separators in a row, or 1 at an end, give an empty part. An " ++
        "empty sep is an error." },
    .{ "join", "join(list, sep?:string (\"\\n\")) -> string: joins string/number items of list " ++
        "(or a tool result's rows, items or lines) with sep, skipping nil items. join(nil) is " ++
        "\"\"." },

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
        "one row). The fields can be string arguments: pick(r, \"a\", \"b\", max?). A " ++
        "\"a.b\" field that an item does not have is a nested path (item.a.b). " ++
        "A field no item has raises with the valid ones. Debug loop: locate " ++
        "evidence (grep{}, query{}, read{}), state a hypothesis, make the smallest " ++
        "fix, check{} and tests{}, then review git{}." },
    .{ "contract", "contract(name:string) -> {name, kind:\"tool\"|\"helper\", args={source, strict?, " ++
        "lenient?, types?, variants={{fields:string[], required:string[]|nil (nil: " ++
        "unknown)}}} or {unknown=true}, returns={{mode, when, " ++
        "shape:\"string\"|\"table\"|\"values\"|\"map\", required?, optional?, item?, fields?, note?, " ++
        "values?, unknown?}}, text}: the argument contract from the native schema or the " ++
        "helper's own check, and the result of each mode; an unknown part says unknown. " ++
        "tostring gives one line per part." },

    .{ "files", "files{path?:string, paths?:string[]|qid, glob?:string, lang?:string, " ++
        "depth?:integer (1=direct children), ignored?:boolean, ext?:string, kind?:string, " ++
        "where?:table, select?:field|field[], order?:field|field[], limit?:integer, " ++
        "offset?:integer, group?:field|field[], agg?:table, having?:table, format?:string, " ++
        "continue?:qid, recall?:qid, schema?:boolean, full?:boolean} -> " ++
        "{rows, count, more, qid, text}: list and filter repo files and directories using " ++
        "shared QueryOpts. Parallel-safe with read{}/grep{}. Pipe r.qid into read{qid=r.qid}." },
    .{ "symbols", "symbols{kind?:\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", " ++
        "path?:string, paths?:string[]|qid, name?:string, glob?:string, lang?:string, " ++
        "symbol?:string, callee?:string, where?:table, select?:field|field[], " ++
        "order?:field|field[], limit?:integer, offset?:integer, group?:field|field[], " ++
        "agg?:table, having?:table, continue?:qid, recall?:qid, schema?:boolean, " ++
        "full?:boolean} -> {rows, count, more, qid, text}: query symbol definitions, " ++
        "references, callers, imports, or calls using shared QueryOpts. Parallel-safe with " ++
        "read{}/grep{}." },
    .{ "db", "db{target?:\"session\"|\"project\"|\"planner\"|\"ymir\"|\"<id>\"|\"<path.db>\", " ++
        "from?:table|entity|qid, sql?:string, args?:any[], of?:session|run, project?:string, " ++
        "where?:table, select?:field|field[], order?:field|field[], limit?:integer, " ++
        "offset?:integer, group?:field|field[], agg?:table, having?:table, format?:string, " ++
        "continue?:qid, recall?:qid, schema?:boolean, full?:boolean, with?:table, " ++
        "queries?:table} -> {rows, count, more, qid?, columns?, text}: query SQLite databases " ++
        "or Ymir entities (sessions, runs, reports, handoffs, plans, backlog, lessons, commits, " ++
        "procs) using shared QueryOpts or read-only SQL SELECT. Call help{db=...} first." },
    .{ "query", "query{from?:entity|table|qid, " ++
        "db?:\"project\"|\"planner\"|\"ymir\"|\"session\"|\"<id>\"|\"<path.db>\", " ++
        "schema?:boolean, sql?:string, " ++
        "args?:any[], path?:string|qid, paths?:string[]|qid, files?:string[], glob?:string, " ++
        "lang?:string, where?:{field=value|{eq,ne,gt,lt,ge,le,like,[\"in\"],not_in,null," ++
        "contains," ++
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
        "{rows, count, more, qid?, columns?, text}: unified query across Repo/AST, " ++
        "structured files, dep/call graph, Git, observability, Ymir data, and SQLite DBs.\n" ++
        "Backends & Entities:\n" ++
        "- Repo & AST (path/paths/glob/lang/match or repo entity): files, symbols, calls, " ++
        "strings, comments, imports, refs, headings, code_blocks, links, pairs; AST: " ++
        "from=\"ast\", lang=\"zig\"|..., match=\"(S-expr)\", inside?, not_inside?, captures?. " ++
        "Repo batch: queries={{id=\"a\",...},{id=\"b\",from=\"a\",...}}. symbols: line is " ++
        "the line of the name, after its attributes or decorators; end_line is the last " ++
        "line. files: path, lang, bytes, lines, ext, frecency, mtime (s; modified), and " ++
        "kind (file|dir; type), ignored, tree_size, depth (1=direct children): naming one of " ++
        "these adds folder rows; ignored=true lists ignored/hidden names (no walk into them); " ++
        "over the byte bound gives partial_reason=file_bytes_max and files_unread.\n" ++
        "- Structured Files (zero shell-out, confined): json, jsonl, sections, zon, toml, " ++
        "csv, env (secret-masked). Scope via path= or files=/paths=.\n" ++
        "- Dep & Call Graph (Tree-sitter): imports, callers (callee=). Passing " ++
        "match/inside/not_inside/captures on imports routes to Repo/AST.\n" ++
        "- Git & Arch: commits, diff, hunks, blame (from_line/to_line), status, branches, " ++
        "git_coupled, git_churn, symbol_history (symbol=, window=, rev=, range=, base=).\n" ++
        "- Observability: logs (path=/paths=, tail=), procs, diagnostics.\n" ++
        "- Ymir entities (default, no db=): runs, events, mail, messages, settings, " ++
        "session_settings, kv, lessons, plans, steps, criteria, entries, decisions, " ++
        "plan_runs, plan_sessions, reports, checks, projects, sessions, branches, reviews, " ++
        "created, backlog, requests, commitments, commitment_parts, strategies, handoffs. " ++
        "Dot-paths traverse relations (runs: plan.title). Scope: runs, reports, handoffs, " ++
        "plans, steps, requests, events, mail, decisions, and messages are scoped to your own " ++
        "session tree by default (0 rows in a fresh session with no subagents); sessions is " ++
        "machine-wide, lessons/backlog are project-wide. Pass of=\"<session_or_run_id>\" " ++
        "(from query{from=\"sessions\"}) to read another session's tree.\n" ++
        "- The Ymir databases (CLOSED WORLD -- ONLY these 4 built-in DBs and ONLY these listed " ++
        "singular SQL tables exist; NOTHING else exists or is readable in these DBs; ALWAYS call " ++
        "schema=true before any sql= and never guess column names; db=\"project\" " ++
        "(run/event/mail/run_*), db=\"planner\", and db=\"ymir\" (queue/ask_log/usage_ledger) " ++
        "are ALSO scoped to your own session tree by default -- pass of=\"<session_or_run_id>\" " ++
        "to inspect another session's rows): " ++
        "query{db=\"project\"|\"planner\"|\"ymir\"|\"session\"|\"<session_or_run_id>\", of?," ++
        " schema=true|sql=...|from=\"<table>\"} (" ++
        "project: event|kv|lesson|mail|run|run_result|run_summary|run_test|setting; " ++
        "planner: criterion|decision|entry|link|plan|plan_seq|run_verdict|step " ++
        "(table is plan, not planner; backlog/requests use query{from=\"backlog\"|\"requests\"}); " ++
        "ymir: ask_log|kv|model_price|queue|usage_ledger; " ++
        "session/<id>: agent_message|event|inbox|item|meta|policy_event|provider_request|" ++
        "queue|setting).\n" ++
        "- Generic SQLite (db=\"project\"|\"planner\"|\"session\"|\"ymir\"|id|\"path.db\"): " ++
        "declarative from=\"<table>\" (auto-FK dot-path LEFT JOINs, with={cte={...}}, " ++
        "queries={...}), OR read-only raw SQL / schema: query{db=\"app.db\", schema=true} " ++
        "(lists tables, columns, " ++
        "and .ymir/notes.json notes) and query{db=\"app.db\", sql=\"SELECT ...\", args?={...}, " ++
        "limit?=200} (max 2000; one SELECT or PRAGMA table_info; writes and credential tables/" ++
        "columns refused; returns {columns, rows, count, more, text}).\n" ++
        "- Cell cap: a cell past 4000B is cut. query{from=..., full=true} keeps up to 32768B " ++
        "in each cell (slice=N keeps N, 1..4000); with sql= use substr(col,1,N) or " ++
        "json_extract(col,'$.k').\n" ++
        "- Subagent handoffs: query{from=\"handoffs\", where={run=\"<run>\"}, full=true} " ++
        "gives the handoff that a run filed with done{}, whole (columns: run, status, " ++
        "summary, body, issues, not_checked, created; where takes run or status; newest " ++
        "first; limit 1..200). subagent.handoff{id=\"<run>\"} gives the handoff text of a " ++
        "run; runs.answer keeps its short result.\n" ++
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
        "lessons: id, topic, title, symptom, cause, fix, body, text\n" ++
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
        "idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}; workflow.run{code?:string | path?:string | name?:string, " ++
        "args?:any, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}; workflow.resume{ref:string} -> {run:string, text:string}; " ++
        "workflow.patch{run:string, code:string} -> {run:string, text:string}." },
    .{ "workflow.start", "workflow.start{code?:string | path?:string | name?:string, " ++
        "args?:any, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}: main only; starts a durable workflow (code, path, or " ++
        "named workflow) that runs on its own; its end comes as mail. " ++
        "Hierarchy: orchestrator > workflow > subagents (the workflow starts its subagents, " ++
        "host checks and reviews). Native names (name=), what each runs, then its args keys:" ++
        prompts.NATIVE_WORKFLOW_ARGS ++ "\n  args of every native workflow: " ++
        prompts.NATIVE_ARGS_COMMON ++ "." },
    .{ "workflow.run", "workflow.run{code?:string | path?:string | name?:string, args?:any, " ++
        "idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}: starts a durable workflow from inline Lua (code), a " ++
        "workspace file (path inside the workspace after symlink resolution, 64 KiB cap), or " ++
        "a saved/native workflow name." },
    .{ "workflow.resume", "workflow.resume{ref:string} -> {run:string, text:string}: resumes " ++
        "a workflow run by id or name from its journal." },
    .{ "workflow.patch", "workflow.patch{run:string, code:string} -> " ++
        "{run:string, text:string}: patches a failed or paused workflow's Lua code and " ++
        "resumes it from its journal." },
    .{ "text", "text(a, b, ...) -> nothing: adds the values to the script's output, joined " ++
        "by a space (a string as it is; a number or boolean as text; a table as JSON, an " ++
        "array of like objects as a TOON table, or its text when it has one)." },
    .{ "print", "print(...) -> nothing: like text, the values joined by a space." },
    .{ "console.log", "console.log(...) -> nothing: like print (console.info, warn, error and debug too)." },
    .{ "store", "store(key:string, value) -> nothing: keeps value (any JSON value) under key for " ++
        "later scripts of this session; load(key) gives it back." },
    .{ "load", "load(key:string) -> the value store(key, value) kept, or nil. Not Lua's load: there " ++
        "is no code loading." },
    .{ "outcome", "outcome() -> {ms, exit?, killed?, ...} | nil: the facts of the last finished call." },
    .{ "try", "try(expr) -> the value of expr, or when expr raises an error {ok=false, text, " ++
        "error, rows={}, items={}, lines={}} (the table of expect=\"any\"; text and error are " ++
        "the whole message with its Next step lines): runs one expression as a protected one, " ++
        "so one failed call does not end the script: return {a = try(read{path=\"a\"}), " ++
        "b = try(read{path=\"b\"})}. A tool result that passed gets ok=true; a value of the " ++
        "script (a list, a number, a string) stays as it is and has no ok; a call that " ++
        "returns text stays a string (expect=\"any\" gives it an ok). flat_map skips a " ++
        "failure: flat_map(paths, function(p) return " ++
        "try(read{path=p}) end). expr runs only inside try; try(f, x) is an error: write " ++
        "try(f(x)), or pcall(f, x) for (ok, value)." },
    .{ "lines", "lines(path) -> iterator: for l, n in lines(path) do gives each line of a " ++
        "file and its number. For a string use s:lines() or string.lines(s)." },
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
    .{ "read", "read{paths={...}} reads every file in one call (400 lines each); " ++
        "read{path} whole up to 800 lines. read{path?:string, lines?:boolean|{a,b}|{{a,b},...}, " ++
        "offset?:integer, limit?:integer, whole?:boolean, json?:boolean, jsonl?:boolean, " ++
        "tail?:integer|boolean, match?:string, match_regex?:boolean, max_bytes?:integer, " ++
        "region?:integer|{line:integer, context?:integer}, symbol?:string, " ++
        "symbols?:string[], outline?:boolean, kinds?:string[], body?:boolean, " ++
        "skeleton?:boolean, callees?:boolean, callers?:boolean, " ++
        "paths?:string[]|qid, qid?:string} -> text (plain read; {structured=true} -> " ++
        "{path, first, last, total, lines} | {path, items}) or text-printable table " ++
        "{mode, entries, paths, content?, lines?, data?, json?, rows?, truncated, text} " ++
        "(unified options). Bare read{path} reads whole file up to 800 lines." },
    .{ "edit", "edit{path, lines={a,b}, replace=...} after a read; line=N with before|after " ++
        "inserts; edits={...} applies disjoint ranges bottom-up (highest lines first, same " ++
        "snapshot). write{}, formatters (zig fmt), and file-modifying run{} invalidate prior " ++
        "read{} snapshots: re-read target lines (read{path, lines={a,b}}) before edit{}, or " ++
        "pass seen=true|\"lint\" (e.g. edit{path=p, lines={a,b}, replace=..., seen=true}, " ++
        "top-level or per item) when lines come from fresh check/compiler/lint/diff output " ++
        "(uses current disk lines, no remap). After an edit/check without re-reading, only " ++
        "lines before earlier edits keep original numbers. edit{path:string, " ++
        "lines:{a,b}, replace:string, seen?:boolean|\"lint\", force?:boolean, dry?:boolean} | " ++
        "edit{path:string, line:integer, last?:integer, before|after|replace:string, " ++
        "seen?:boolean|\"lint\", force?:boolean, dry?:boolean} | edit{path:string, " ++
        "edits:{{lines:{a,b}, replace:string, seen?:boolean|\"lint\"} | {line:integer, " ++
        "before|after|replace:string, seen?:boolean|\"lint\"}, ...}, seen?:boolean|\"lint\", " ++
        "force?:boolean, dry?:boolean} | edit{glob|paths|qid, find:string, with:string, " ++
        "mode?:\"replace\"|\"steps\", regex?:boolean, kinds?:string[], expect?:integer, " ++
        "force?:boolean, dry?:boolean} | edit{glob|paths|qid, " ++
        "steps:{{find,with,...}|{insert,before|after}|{delete,...}}, " ++
        "mode?:\"replace\"|\"steps\", expect?:integer, force?:boolean, dry?:boolean} -> " ++
        "mode, text}. Atomic per call; positional edits use inclusive line numbers from read{}; " ++
        "force=true accepts an edit that the syntax guard refuses." },
    .{ "grep", "grep{pattern?:string | patterns?:string[], path?:string, glob?:string, " ++
        "ext?:string, regex?:boolean, literal?:boolean, case?:\"sensitive\"|\"insensitive\"|" ++
        "\"smart\", count?:boolean, depth?:integer, limit?:integer, max?:integer, " ++
        "context?:integer, lines?:[integer,integer], expand?:\"none\"|\"definition\", " ++
        "body?:boolean, where?:table, select?:field|field[], order?:string} -> " ++
        "{rows, count, more, qid, paths, total, text}: text/regex search with shared " ++
        "QueryOpts (where, select, order, limit). Pipes via r.qid into read{qid=r.qid} and " ++
        "edit{qid=r.qid, steps=...}." },
    .{ "http", "http{url:string, " ++
        "method?:\"GET\"|\"POST\"|\"PUT\"|\"PATCH\"|\"DELETE\"|\"HEAD\", " ++
        "headers?:table, query?:table, body?:string, json?:any, " ++
        "body_kind?:\"none\"|\"text\"|\"json\"|\"form\", auth?:table, credentials?:table, " ++
        "credential_bindings?:table, timeout_ms?:integer (30000, max 120000), " ++
        "max_response_bytes?:integer (262144, max 4194304)} -> " ++
        "{ok, status, headers, body, json?, truncated, redacted, text}: vault-backed HTTPS " ++
        "with response redaction and r.json auto-parse (when untruncated JSON)." },
    .{ "help", "help(query?:string, " ++
        "opts?:{kind?:\"builtin\"|\"mcp\"|\"plugin\", limit?:integer}) | " ++
        "help{load:string|string[], full?:boolean} | help{db:string|string[], full?:boolean} | " ++
        "help{drop:string|string[]|\"all\"} | help{topics:true} -> string: fuzzy capability " ++
        "search and on-demand deduplicated topic cards (" ++ topics.VALID_NAMES_CSV ++ ")." },
    .{ "continue", "continue{run:string} -> resumes a paused wait script with locals intact " ++
        "(must be the sole statement in the script)." },
    .{ "resume", "resume{run:string, edit?, lines?|line?, replace?|before?|after?} -> " ++
        "result: patches a failed kept script and runs it on; writes that already ran are " ++
        "not run again." },
    .{ "backlog", "backlog{add?:string, kind?:\"task\"|\"question\", id?:integer, " ++
        "done?:string, blocked?:string, state?:string (user-only), answer?:string (user-only)} " ++
        "-> {id, state, text}: adds or updates a session backlog item (bare call auto-outputs " ++
        "receipt)." },
    .{ "branch", "branch{run:string, disposition:\"held_for_user\"|\"rejected\"|" ++
        "\"superseded\", reason:string} | branch{prune:true, run?:string, runs?:string[], " ++
        "confirm?:boolean} -> {..., text}: records branch disposition or prunes branches." },
    .{ "request", "request{text?:string, " ++
        "kind?:\"request\"|\"constraint\"|\"question\"|\"task\", " ++
        "id?:integer, state?:\"open\"|\"approved\"|\"rejected\"|\"done\"|\"blocked\"|" ++
        "\"queued\"|\"in_lane\"|\"dropped\", run?:string, rank?:integer, done?:string, " ++
        "blocked?:string, decision?:string} -> {id, kind, state, text, run, rank, session, " ++
        "decision}: creates or updates a backlog request (kind=\"said\" is host-only)." },
    .{ "commitment", "commitment{add?:string, kind?:\"feature\"|\"fix\"|\"bench\"|\"tuning\"|" ++
        "\"text\"|\"cleanup\", source?:table, parts?:table[], run?:string, id?:integer, " ++
        "part?:integer, state?:\"open\"|\"owned\"|\"in_lane\"|\"merged\"|\"verified\"|" ++
        "\"dropped\", branch?:string, commit?:string, gate?:string, test?:string, " ++
        "reason?:string, check?:boolean, file?:string} -> {..., text}: tracks commitments and " ++
        "completion gates." },
    .{ "plan", "plan{title?:string, summary?:string, steps?:(string|table)[], step?:integer, " ++
        "state?:\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\", brief?:string, " ++
        "accept?:string[], checks?:table[], notes?:string, " ++
        "action?:\"create\"|\"step\"|\"entry\"|\"decide\"|\"show\"|\"list\"|\"drop\"|" ++
        "\"continuation\", plan?:integer (id= is plan=)} -> {plan?, id?, text}: creates or " ++
        "updates a live session plan (local pl = plan{...}; plan{id=pl.id, step=1, " ++
        "state=\"active\"}) (in planner.db and re-injected across folds; bare call auto-outputs " ++
        "receipt). steps: " ++ prompts.PLAN_STEP_FORM },
    .{ "ask_user", "ask_user{questions={{question, options?|kind?}} " ++
        "(1-8 items; optional header, context, multi, allow_other, recommendation, min, " ++
        "max, unit; kind: \"choice\"|\"confirm\"|\"number\"|\"rank\"|\"text\"; " ++
        "options: {label, description?, recommended?, preview?}[] or string[])} -> " ++
        "string (or {text, metadata?, navigation?} with structured=true): asks the user " ++
        "structured questions." },
    .{ "skill", "skill{load?:string | drop?:string | select?:string | deselect?:string} -> " ++
        "string: call bare as skill{load=\"name\"} (auto-outputs status & injects skill text " ++
        "when not already loaded; warns if already loaded; raises on missing/unreadable file; " ++
        "no text() or .ok needed)." },
    .{ "console", "console.log(...) | .info(...) | .warn(...) | .error(...) | .debug(...) " ++
        "-> nothing: prints values joined by a space." },
    .{ "json", "json.encode(v) -> string; json.decode(s) -> value; json.array(t?) -> t; " ++
        "json.object(t?) -> t; json.null." },
    .{ "run", "run{cmd?:string | command?:string | argv?:string[], cwd?:string, dir?:string, " ++
        "env?:table, timeout?:integer, background?:boolean, job?:string, " ++
        "wait?:integer|boolean, kill?:boolean, status_only?:boolean, " ++
        "expect?:\"ok\"|\"any\"|\"fail\", " ++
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
    .{ "commitment", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "add",    "kind",   "source", "parts", "run",    "id",    "part", "state",
                "branch", "commit", "gate",   "test",  "reason", "check", "file",
            },
            .required = &.{},
        },
    } } },
    .{ "plan", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "action", "title",   "summary", "steps", "plan",   "id",       "step",   "state",
                "brief",  "who",     "needs",   "uses",  "accept", "notes",    "skills", "checks",
                "kind",   "verdict", "text",    "what",  "why",    "evidence", "result", "decision",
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
                "{path:string, line:integer, why:string}[]",
                "{text:string, owner:string}[]",
                "{text:string, verdict:\"pass\"|\"fail\"|\"unverified\", " ++
                    "evidence?:{cmd:string, exit?:integer, log?:string}|" ++
                    "{path:string, line:integer}}[]",
                "{criterion:string, hint:string}[]",
                "string",
                "{item:string, evidence:string}[]",
                "string[]",
                "string",
            },
        },
    } } },
    .{ "edit", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "path", "file", "lines", "replace", "before", "after", "seen", "force", "dry",
            },
            .required = &.{ "path", "lines" },
        },
        .{
            .fields = &.{
                "path", "file", "line", "last", "before", "after", "replace", "seen", "force",
                "dry",
            },
            .required = &.{ "path", "line" },
        },
        .{
            .fields = &.{ "path", "file", "edits", "seen", "force", "dry" },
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
                "pattern", "patterns", "path",  "glob",   "ext",     "regex", "literal",
                "case",    "count",    "limit", "max",    "context", "lines", "depth",
                "expand",  "body",     "where", "select", "order",
            },
            .required = &.{},
        },
    } } },
    .{ "help", Arguments{ .variants = &.{
        .{
            .fields = &.{ "query", "kind", "limit" },
            .required = &.{"query"},
        },
        .{
            .fields = &.{ "load", "full" },
            .required = &.{"load"},
        },
        .{
            .fields = &.{ "db", "full" },
            .required = &.{"db"},
        },
        .{
            .fields = &.{"drop"},
            .required = &.{"drop"},
        },
        .{
            .fields = &.{ "topics", "list" },
            .required = &.{},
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
    .{ "read", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "path",      "paths",    "qid",     "offset",  "limit",   "whole",
                "lines",     "json",     "jsonl",   "tail",    "match",   "match_regex",
                "max_bytes", "region",   "symbol",  "symbols", "outline", "kinds",
                "body",      "skeleton", "callees", "callers",
            },
            .required = &.{},
        },
    } } },
    .{ "retry", Arguments{ .variants = &.{
        .{
            .fields = &.{ "attempts", "fn", "delay_ms" },
            .required = &.{ "attempts", "fn" },
        },
    } } },
    .{ "request", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "text", "kind", "id", "state", "run", "rank", "done", "blocked", "decision",
            },
            .required = &.{},
            .types = &.{
                "string",
                "\"request\"|\"constraint\"|\"question\"|\"task\"",
                "integer",
                "\"open\"|\"approved\"|\"rejected\"|\"done\"|\"blocked\"|" ++
                    "\"queued\"|\"in_lane\"|\"dropped\"",
                "string",
                "integer",
                "string",
                "string",
                "string",
            },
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
        .{ .fields = &.{ "args", "dir" }, .required = &.{"args"} },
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
    .{ "procs", Arguments{ .variants = &.{
        .{
            .fields = &.{ "match", "regex" },
            .required = &.{},
        },
    } } },
    .{ "files", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "path",   "paths",   "glob",  "lang",  "depth",    "ignored", "ext",
                "kind",   "lines",   "bytes", "mtime", "where",    "select",  "order",
                "limit",  "offset",  "group", "agg",   "having",   "count",   "format",
                "by",     "value",   "slice", "full",  "continue", "cursor",  "recall",
                "schema", "partial",
            },
            .required = &.{},
        },
    } } },
    .{ "symbols", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "kind",       "path",     "paths",     "glob",    "lang",   "name",
                "symbol",     "callee",   "from_line", "to_line", "match",  "inside",
                "not_inside", "captures", "rev",       "range",   "base",   "staged",
                "where",      "select",   "order",     "limit",   "offset", "group",
                "agg",        "having",   "count",     "format",  "by",     "value",
                "slice",      "full",     "continue",  "cursor",  "recall", "schema",
                "partial",
            },
            .required = &.{},
        },
    } } },
    .{ "db", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "target",  "from",     "sql",    "args",   "of",     "project", "with",
                "queries", "rev",      "range",  "base",   "staged", "window",  "tail",
                "name",    "where",    "select", "order",  "limit",  "offset",  "group",
                "agg",     "having",   "count",  "format", "by",     "value",   "slice",
                "full",    "continue", "cursor", "recall", "schema", "partial",
            },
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
        .{
            .fields = &.{ "db", "sql", "schema", "args", "limit", "project", "of", "partial" },
            .required = null,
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
            .fields = &.{ "query", "q", "text", "in", "scope", "limit", "k", "n" },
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
    .{ "agent.status", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "ids",  "id",      "state",        "match",      "plan",
                "step", "merged",  "has_worktree", "has_branch", "older_than",
                "tree", "orphans", "leftovers",    "offset",     "limit",
            },
            .required = &.{},
        },
    } } },
    .{ "subagent.code", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "accept",     "fix",         "issue",    "pr",
                "query",    "query_skip", "name",        "label",    "model",
                "effort",   "worktree",   "lessons",     "step",     "plan",
                "brief",    "group",      "policy",      "metadata", "request",
                "strategy", "handoff",    "base_branch", "from",
            },
            .required = &.{ "task", "accept" },
        },
    } } },
    .{ "subagent.fix", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "accept",     "issue",       "pr",       "fix",
                "query",    "query_skip", "name",        "label",    "model",
                "effort",   "worktree",   "lessons",     "step",     "plan",
                "brief",    "group",      "policy",      "metadata", "request",
                "strategy", "handoff",    "base_branch", "from",
            },
            .required = &.{ "task", "accept" },
        },
    } } },
    .{ "subagent.investigate", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",       "issue",    "pr",          "fix",      "query",
                "query_skip", "name",     "label",       "model",    "effort",
                "inline",     "worktree", "lessons",     "step",     "plan",
                "brief",      "group",    "policy",      "metadata", "request",
                "strategy",   "handoff",  "base_branch", "from",
            },
            .required = &.{"task"},
        },
    } } },
    .{ "subagent.design", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",    "query",    "query_skip", "name",        "label",
                "model",   "effort",   "worktree",   "lessons",     "step",
                "plan",    "brief",    "group",      "policy",      "metadata",
                "request", "strategy", "handoff",    "base_branch", "from",
            },
            .required = &.{"task"},
        },
    } } },
    .{ "subagent.docs", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "accept",  "query",    "query_skip", "name",
                "label",    "model",   "effort",   "worktree",   "lessons",
                "step",     "plan",    "brief",    "group",      "policy",
                "metadata", "request", "strategy", "handoff",    "base_branch",
                "from",
            },
            .required = &.{ "task", "accept" },
        },
    } } },
    .{ "subagent.review", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",     "of",         "pr",          "issue",    "fix",
                "query",    "query_skip", "name",        "label",    "model",
                "effort",   "worktree",   "lessons",     "step",     "plan",
                "brief",    "group",      "policy",      "metadata", "request",
                "strategy", "handoff",    "base_branch", "from",
            },
            .required = &.{ "task", "of" },
        },
    } } },
    .{ "subagent.eval", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "of",       "task",       "goal",        "accept",   "checks",
                "query",    "query_skip", "name",        "label",    "model",
                "effort",   "worktree",   "lessons",     "step",     "plan",
                "brief",    "group",      "policy",      "metadata", "request",
                "strategy", "handoff",    "base_branch", "from",
            },
            .required = &.{"of"},
        },
    } } },
    .{ "subagent.summarize", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "of",       "task",    "audience", "scope",   "since",
                "name",     "label",   "model",    "effort",  "lessons",
                "step",     "plan",    "brief",    "group",   "policy",
                "metadata", "request", "strategy", "handoff", "base_branch",
                "from",
            },
            .required = &.{"of"},
        },
        .{
            .fields = &.{
                "scope",    "task",    "audience", "of",      "since",
                "name",     "label",   "model",    "effort",  "lessons",
                "step",     "plan",    "brief",    "group",   "policy",
                "metadata", "request", "strategy", "handoff", "base_branch",
                "from",
            },
            .required = &.{"scope"},
        },
        .{
            .fields = &.{
                "task",     "of",      "audience", "scope",   "since",
                "name",     "label",   "model",    "effort",  "lessons",
                "step",     "plan",    "brief",    "group",   "policy",
                "metadata", "request", "strategy", "handoff", "base_branch",
                "from",
            },
            .required = &.{"task"},
        },
    } } },
    .{ "subagent.specialist", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "name",       "label",   "task",     "specialist", "query",
                "query_skip", "model",   "effort",   "worktree",   "lessons",
                "step",       "plan",    "brief",    "group",      "policy",
                "metadata",   "request", "strategy", "handoff",    "base_branch",
                "from",
            },
            .required = &.{ "name", "task" },
        },
    } } },
    .{ "subagent.orchestrator", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "task",        "goal",       "accept",  "name",     "label",
                "query",       "query_skip", "model",   "effort",   "worktree",
                "lessons",     "step",       "plan",    "brief",    "group",
                "policy",      "metadata",   "request", "strategy", "handoff",
                "base_branch", "from",
            },
            .required = &.{"task"},
        },
    } } },
    .{ "subagent.list", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "ids",  "id",      "state",        "match",      "plan",
                "step", "merged",  "has_worktree", "has_branch", "older_than",
                "tree", "orphans", "leftovers",    "offset",     "limit",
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
    .{ "try", Arguments{ .variants = &.{
        .{ .fields = &.{"expr"}, .required = &.{"expr"} },
    } } },
    .{ "wait", Arguments{ .variants = &.{
        .{
            .fields = &.{ "ids", "mail", "seconds", "call", "timeout", "for", "arg", "job" },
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
                "action", "code", "name", "args", "idempotency_key", "source_revision",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "action", "path", "name", "args", "idempotency_key", "source_revision",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{
                "action", "name", "args", "idempotency_key", "source_revision",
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
                "code", "name", "args", "idempotency_key", "source_revision",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "path", "name", "args", "idempotency_key", "source_revision",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{ "name", "args", "idempotency_key", "source_revision" },
            .required = &.{"name"},
        },
    } } },
    .{ "workflow.run", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "code", "name", "args", "idempotency_key", "source_revision",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "path", "name", "args", "idempotency_key", "source_revision",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{ "name", "args", "idempotency_key", "source_revision" },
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
        \\    {"mode":"data","optional":[],"required":["ok","report","items","text"],
        \\     "shape":"table","when":"always"}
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
        \\    {"mode":"data","optional":["truncated"],
        \\     "required":["ok","exit","text","stdout","stderr"],
        \\     "shape":"table","when":"args (a git command line)"},
        \\    {"mode":"data","optional":["branch","head","upstream","base","fork","ahead","behind","rev","message","status","log","diff","check","hunks","blame","show","symbols","audit","history"],
        \\     "required":["ok","exit","text","stdout","stderr"],
        \\     "shape":"table","when":"report form (default or structured=true)"}
        \\]
    },
    .{
        "grep",
        \\[
        \\    {"mode":"data","optional":["groups","qid","total","truncated"],"required":["rows","count","more","paths","mode","text"],"shape":"table","when":"default (without context, expand, or body)"},
        \\    {"mode":"text","shape":"string","when":"with context, expand, or body"},
        \\    {"item":{"optional":["col","symbol","kind","last","def","before","after"],
        \\      "required":["path","line","text"]},"mode":"lines",
        \\      "optional":["total","paths","note"],"required":["items","rows","truncated"],
        \\      "shape":"table","when":"structured=true"},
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
        "files",
        "[{\"mode\":\"data\",\"optional\":[\"qid\",\"issues\",\"partial\",\"truncated\"]," ++
            "\"required\":[\"rows\",\"count\",\"more\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "symbols",
        "[{\"mode\":\"data\",\"optional\":[\"qid\",\"issues\",\"partial\",\"truncated\"]," ++
            "\"required\":[\"rows\",\"count\",\"more\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "db",
        "[{\"mode\":\"data\",\"optional\":[\"qid\",\"columns\",\"issues\",\"partial\",\"truncated\"]," ++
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
        "continue",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
    },
    .{
        "resume",
        "[{\"mode\":\"text\",\"shape\":\"string\",\"when\":\"always\"}]",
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
        "subagent.orchestrator",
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
        "agent.status",
        "[{\"mode\":\"values\",\"shape\":\"values\",\"values\":[" ++
            "{\"name\":\"rows\",\"type\":\"table[]\"},{\"name\":\"text\",\"type\":\"string\"}]," ++
            "\"when\":\"always\"}]",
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
        "plan",
        "[{\"mode\":\"data\",\"optional\":[\"plan\",\"id\",\"starts\"]," ++
            "\"required\":[\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "ask_user",
        TOOL_RETURNS_JSON,
    },
    .{
        "try",
        "[{\"mode\":\"value\",\"shape\":\"values\",\"values\":[" ++
            "{\"name\":\"value\",\"type\":\"any\"}],\"when\":\"expr gives a value\"}," ++
            "{\"mode\":\"failure\",\"optional\":[],\"required\":[\"ok\",\"text\",\"error\"," ++
            "\"rows\",\"items\",\"lines\"],\"shape\":\"table\",\"when\":\"expr raises an error\"}]",
    },
    .{
        "retry",
        "[{\"mode\":\"value\",\"shape\":\"values\",\"values\":[" ++
            "{\"name\":\"value\",\"type\":\"any\"}],\"when\":\"fn returns a non-failure value or final ok=false table\"}]",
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

pub const DATA_POINTER = prompts.DATA_POINTER;
pub const EXAMPLES = prompts.EXAMPLES;
pub const ARGS_OF = std.StaticStringMap([]const u8).initComptime(.{.{ "check", "check" }});
pub const PLAN_ACTIONS = prompts.PLAN_ACTIONS;
pub const TOOL_RETURNS_JSON =
    "[{\"mode\":\"text\",\"when\":\"default\",\"shape\":\"string\"},{\"mode\":\"data\",\"when\":\"structured=true\",\"shape\":\"table\",\"required\":[\"text\"],\"optional\":[\"metadata\",\"navigation\"]}]";
pub const UNKNOWN_RETURNS_JSON =
    "[{\"unknown\":true}]";
pub const WORKFLOW_GUIDE = prompts.WORKFLOW_GUIDE;
