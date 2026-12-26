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
    const Root = enum {
        http,
        run,
        procs,
        edit,
        write,
        mv,
        cp,
        mkdir,
        rm,
        chmod,
        ln,
        touch,
        git,
        subagent,
        workflow,
        mcp,
        help,
    };
    return switch (std.meta.stringToEnum(Root, root) orelse return null) {
        .http => .{ .capability = .http },
        .run, .procs => .{ .capability = .shell },
        .edit, .write, .mv, .cp, .mkdir, .rm, .chmod, .ln, .touch => .{ .capability = .write },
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
        "Rules: flat top-level fields, never result={...}; host auto-fills red_green, git, " ++
        "not_checked, and checks from check/tests/steps (NOT run). A pass of a run that changed " ++
        "files needs at least 1 check with exit 0, and status=\"pass\" fails if any recorded " ++
        "check/tests/steps exited non-zero: pass explicit checks={{cmd=\"...\", exit=0}} when " ++
        "verified via run or if an earlier or unrelated command failed, else use " ++
        "status=\"issues\". issues={\"...\"} and not_checked={\"...\"} take " ++
        "plain string lists (never tables).\n" ++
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
        "wait{seconds=N} with no ids waits for mail too. To wait for runs, use " ++
        "workflow.wait{ids={...}, seconds?}; runs= is a field of the wait{} of workflow code " ++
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

    .{ "re", "re.find(s, re, init?, flags?) -> start, end, captures... | nil (byte offsets); re.match -> " ++
        "match | captures | nil (unanchored); re.find_all(s, re, flags?) -> list (string per match/1st group, or " ++
        "table {[1..N], <k>=...} when >=2 or named (?<k>...)); re.gmatch(s, re, flags?) -> iterator; " ++
        "re.gsub(s, re, repl, n?, flags?) -> string, count (repl: %0-%9/%% str, table or fn). " ++
        "Regex (linear-time): \\d \\D \\w \\W \\s \\S \\b \\B (ASCII) \\A \\z \\xHH \\u{H+} [[:alpha:]]..[[:xdigit:]] [[:^...:]] " ++
        "\\p{...}/\\P{...}/\\pL (also in [...]); (?:...) (?<k>...) (?P<k>...) (?i:...) (?=...) (?!...) (?<=...) (?<!...) " ++
        "(variable-length lookbehind OK) * + ? *? +? ?? {n,m} {n,m}? | ^ $; no backrefs; max 32 groups (named count). " ++
        "flags: i, m, s (dotall: default ON in re.*, OFF in grep{}), x, b (leading/flags= byte mode). " ++
        "string.find/match/gmatch/gsub: Lua % patterns." },
    .{ "fmt", "fmt(format, ...) -> string; string.format is the same: %s %d %i %f %g %e %x %X %o " ++
        "%c %q %%, with flags, width and precision; %v is %s of any value (a table as JSON)." },
    .{ "where", "where(list|str, pred:table|string|function) -> Collection|list: filters items (or lines) matching {k=v|op}, bare {op=v}, truthy \"key\", or fn(item, i); pushes down on files/symbols/grep/db. Pure; nil gives {}." },
    .{ "select", "select(list, cols:string[]) -> Collection|list: projects each row to only the named columns; pushes down on files/symbols/db. Pure; nil gives {}." },
    .{ "filter", "filter(list|str, pred:table|string|function) -> list: the items (or lines " ++
        "of a string / text tool result) that a match pattern {k=v|op, ...} or operator table " ++
        "{contains|not_contains|prefix|starts_with|not_prefix|not_starts_with|suffix|ends_with|" ++
        "not_suffix|not_ends_with|match|ne|lt|le|lte|gt|ge|gte|in|one_of|any_of|not_in=...} " ++
        "matches, that have a truthy field \"key\" (\"a.b\" is a nested " ++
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
        "with no item 1. count(nil) is 0. A tool result (read{}, grep{}, files{}, symbols{}, db{}) with a " ++
        "string counts that pattern in its text: count(read{path=p}, \"TODO\"); with no " ++
        "pred, {k=v} or fn it is its rows, items or lines list: count(symbols{...}, " ++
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
    .{ "sort_by", "sort_by(list, key_or_fn?:string|table|function, order?:\"asc\"|\"desc\"|boolean) " ++
        "-> list: a new list in the order of item[key], multi-key {\"a\",\"-b\"}, fn(item, i) or the item itself; " ++
        "leading \"-\" (e.g. \"-calls\") always sorts descending; \"desc\" or true is descending. " ++
        "Numbers come before strings, a nil key is last, equal keys keep the order of the input." },
    .{ "take", "take(list|str, n:integer, offset?:integer (1)) -> list: first n items/lines " ++
        "starting at offset, or last -n when n < 0. Pure; nil gives {}; tool results unwrap." },
    .{ "slice", "slice(read_res|list|str, first:integer, last:integer) -> string: 1-based " ++
        "inclusive line slice joined by \"\\n\" (respects read{}.first; clamps bounds; disjoint " ++
        "gives \"\"). Pure; nil gives \"\"." },
    .{ "top", "top(list, key_or_fn?:string|function, n?:integer (15)) | top(list, n?:integer) " ++
        "-> list of {key, count}: frequency table sorted by count descending (alias of count_by)." },
    .{ "contains", "contains(list|str, val) -> boolean: exact element membership on a list, or " ++
        "literal substring check on a string. Pure; nil gives false." },
    .{ "each", "each(list, fn(item, i)) -> list: runs fn for side effects on each item (returning " ++
        "explicit false stops early) and returns the original list/result unchanged. nil gives nil." },
    .{ "reduce", "reduce(list, init, fn(acc, item, i) -> next_acc) | reduce(list, fn, init) -> acc: " ++
        "folds items into one accumulated value without loops. Pure; nil/empty gives init." },
    .{ "range", "range(n) | range(a, b, step?) -> list: inclusive integer sequence ({1..n} or " ++
        "{a, a+step, ...}, positive or negative step; replaces numeric for loops)." },
    .{ "iterate", "iterate(init, fn(cur, step) -> next|nil, max?=1024) -> list: collects {init, " ++
        "fn(init, 1), ...} while non-nil up to max items (replaces while loops)." },
    .{ "take_while", "take_while(list, pred) -> list: leading prefix matching pred (fn, table, or " ++
        "key), stopping at the first miss. Pure; nil gives {}." },
    .{ "scan", "scan(list, init, fn(acc, item, i) -> next_acc) | scan(list, fn, init) -> list: " ++
        "prefix fold returning each intermediate accumulator value. Pure; nil/empty gives {}." },
    .{ "agg", "agg(list, group?:string|string[]|function, {col=\"count\"|\"count_if(f)\"|" ++
        "\"count_distinct(f)\"|\"count_distinct_if(f,expr)\"|\"sum(f)\"|\"avg(f)\"|\"min(f)\"|" ++
        "\"max(f)\"|\"first(f)\"}, order?:string) -> list: grouped or 1-row ungrouped " ++
        "(:agg(spec)) aggregation; group accepts \"col\", {\"c1\",\"c2\"}, or fn(item, i); " ++
        "optional order=\"-col\" sorts." },
    .{ "union", "union(a, b, ...) -> list: flat spliced list across inputs (auto-unwraps tool " ++
        "results; skips nil, empty tables, and try() failures with ok == false)." },
    .{ "concat", "concat(a, b, ...) -> list: concatenates lists/results in order (alias of union; " ++
        "auto-unwraps tool results; skips nil, empty tables, and try() failures with ok == false)." },
    .{ "sum", "sum(list, key_or_fn?:string|function) -> number: sums numbers (or item[key], " ++
        "or fn(item, i)), skipping nil. Pure; nil/empty gives 0; tool results unwrap." },
    .{ "stats", "stats(list, key_or_fn?:string|function) -> {count, sum, min?, max?, avg?}: " ++
        "single-pass numeric summary ({count=0, sum=0} when empty). Pure; tool results unwrap." },
    .{ "first", "first(list, pred?:table|string|function) -> item|nil: first non-nil item, " ++
        "or first item matching pred (same forms as filter). Pure; nil gives nil." },
    .{ "index_by", "index_by(list, key_or_fn:string|function, val_k_or_fn?:string|function) " ++
        "-> table: lookup map {[key] = item|val} (last wins; nil/NaN keys skipped). Pure; nil gives {}." },
    .{ "partition", "partition(list, pred?:table|string|function) -> {ok=list, err=list}: " ++
        "without pred, splits try(...) failure tables (item.ok == false) into err and everything " ++
        "else into ok; with pred (same forms as filter), splits matches into ok and rest into " ++
        "err. Pure; nil gives {ok={}, err={}}." },
    .{ "or_else", "or_else(val, fallback_or_fn) -> val|fallback: returns val unless val is nil, " ++
        "json.null, or a failure table (val.ok == false); otherwise returns fallback (or calls " ++
        "fallback(val) when fallback is a function). Chains as v:or_else(fallback) on any value." },
    .{ "retry", "retry{attempts:integer (1..10), fn:function(attempt), delay_ms?:integer (0..5000)} " ++
        "-> result: calls fn(attempt) up to attempts times, retrying when fn throws or returns a " ++
        "table with ok == false. Returns first non-failure result, final ok == false table, or " ++
        "rethrows final error." },
    .{ "keys", "keys(t:table) -> list: the keys of t, numbers in rising order, then strings in " ++
        "byte order, then any other key. keys(nil) is {}." },
    .{ "values", "values(t:table) -> list: the values of t in deterministic keys(t) order. " ++
        "values(nil) is {}." },
    .{ "where_any", "where_any(list, {pred1, pred2, ...}) / xs:where_any{...} -> list: keeps items " ++
        "matching ANY predicate in the list (OR, null-safe). Pure; nil gives {}." },
    .{ "having", "having(list, pred) / xs:having{...} -> list: SQL alias of :where(pred), typically after :agg(...)." },
    .{ "rename", "rename(list|row, {old=\"new\", ...}) / xs:rename{...} -> list: immutable copy renaming keys; on symbols refs with string new_name, runs AST-safe rename." },
    .{ "pluck", "pluck(list, \"col\") / xs:pluck(\"col\") -> list: dense flat scalar list of non-nil values; pushes down inside :where{col={one_of=...}}." },
    .{ "distinct", "distinct(list, key_or_fn?) / xs:distinct(k?) -> list: SQL alias of :uniq(k?)." },
    .{ "order_by", "order_by(list, key_or_list?, dir?) / xs:order_by{\"col\",\"-col2\"} -> list: SQL alias of :sort_by." },
    .{ "limit", "limit(list, n, offset?) / xs:limit(n) -> list: SQL alias of :take(n)." },
    .{ "offset", "offset(list, n) / xs:offset(n) -> list: SQL alias of :drop(n)." },
    .{ "inner_join", "inner_join(left, right, {on=,prefix?,select?,drop_rk?}|lk, rk?, opts?) -> list: SQL alias of :join_by." },
    .{ "intersect", "intersect(left, right, {on=}|lk?, rk?) -> list: SQL alias of :semi_join." },
    .{ "except", "except(left, right, {on=}|lk?, rk?) -> list: SQL alias of :anti_join." },
    .{ "top_per", "top_per(list, group, order, n) / xs:top_per(\"dir\", \"-lines\", 3) -> list: exact top-N rows per partition." },
    .{ "window", "window(list, {partition?, order?, limit?, row_number?, rank?, pct?, running_sum?}) -> list: SQL window functions over partitions." },
    .{ "extract", "extract(list, \"col\", pat, {keep?}?) -> list: merges RE2 named (?<k>...) captures into rows (drops non-matches unless keep=true)." },
    .{ "union_all", "union_all(a, b, ...) / xs:union_all(ys) -> list: SQL alias of :concat (UNION ALL)." },
    .{ "parse_files", "files{...}:parse_files(fn(content, f)->rows | {json=true|jsonl=true}) -> list: dirsql --on-file virtual table builder." },
    .{ "sections", "files{...}:sections(pat?) -> list: splits files by heading/delimiter regex into {path,dir,index,line,end_line,header,body,lines,bytes}." },
    .{ "extend", "extend(list|row, {col=val|fn, ...}|fn) / xs:extend{...} -> list|row: immutable " ++
        "shallow copy adding/updating derived or constant columns on each row (or a single row)." },
    .{ "entries", "entries(t:table, {leaves=true}?) / t:entries() -> list: " ++
        "{{key, value}, ...} in " ++
        "deterministic keys(t) order (bridges group_by maps into :map/:sort_by chains). " ++
        "leaves=true: one row for each nested value, key = its path (labels.paste, items[1]); " ++
        "over a limit it is an error, never a part. entries(nil) is {}." },
    .{ "enumerate", "enumerate(xs:list|read|string, start?:integer (1)) / xs:enumerate(start?) -> " ++
        "list: {{index, value}, ...} (defaults to read{}.first on sliced read{} results; enumerate(nil) is {})." },
    .{ "split", "split(text:string, sep?:string (\"\\n\")) -> list: the parts of text between " ++
        "each literal sep; 2 separators in a row, or 1 at an end, give an empty part. An " ++
        "empty sep is an error." },
    .{ "join", "join(list, sep?:string (\"\\n\")) -> string: joins string/number items of list " ++
        "(or a tool result's rows, items or lines) with sep, skipping nil items. join(nil) is " ++
        "\"\"." },
    .{ "reject", "reject(list|str, pred:table|string|function) -> list: inverse of filter — keeps items/lines not matching pred." },
    .{ "drop", "drop(list|str, n:integer) -> list: drops the first n items (or last |n| when n < 0)." },
    .{ "last", "last(list, pred?:table|string|function) -> item|nil: last item (or last matching pred), or nil." },
    .{ "min_by", "min_by(list, key_or_fn:string|function) -> item|nil: item minimizing key_or_fn in O(N)." },
    .{ "max_by", "max_by(list, key_or_fn:string|function) -> item|nil: item maximizing key_or_fn in O(N)." },
    .{ "any", "any(list, pred?:table|string|function) -> boolean: true if any item matches pred (omitted: non-empty; short-circuits)." },
    .{ "every", "every(list, pred:table|string|function) -> boolean: true if every item matches pred (empty: true; short-circuits)." },
    .{ "none", "none(list, pred?:table|string|function) -> boolean: true if no item matches pred (omitted: empty; short-circuits)." },
    .{ "reverse", "reverse(list) -> list: returns items in reverse order." },
    .{ "compact", "compact(list) -> list: drops nil, json.null, empty strings, and try() failure tables {ok=false}." },
    .{ "chunk", "chunk(list, size:integer) -> list of lists: splits list into batches of at most size items." },
    .{ "zip", "zip(list1, list2) -> list of {a, b}: pairs items from two lists up to min(#list1, #list2)." },
    .{ "pipe", "pipe(val, fn:function, ...) -> any: calls fn(val, ...) inline inside a `:` chain." },
    .{ "join_by", "join_by(left, right, left_key:string|function, right_key?:string|function) -> list: O(N+M) inner hash join merging matching row fields." },
    .{ "left_join", "left_join(left, right, left_key:string|function, right_key?:string|function) -> list: O(N+M) left outer hash join enriching left rows with matching right fields." },
    .{ "semi_join", "semi_join(left, right, left_key?:string|function, right_key?:string|function) -> list: keeps left items whose key exists in right (also accepts scalar lists)." },
    .{ "anti_join", "anti_join(left, right, left_key?:string|function, right_key?:string|function) -> list: keeps left items whose key is absent from right (dead-code/diff; also accepts scalar lists)." },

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
        "evidence (grep{}, files{}, symbols{}, db{}, read{}), state a hypothesis, make the smallest " ++
        "fix, check{} and tests{}, then review git{}." },
    .{ "contract", "contract(name:string) -> {name, kind:\"tool\"|\"helper\", args={source, strict?, " ++
        "lenient?, types?, variants={{fields:string[], required:string[]|nil (nil: " ++
        "unknown)}}} or {unknown=true}, returns={{mode, when, " ++
        "shape:\"string\"|\"table\"|\"values\"|\"map\", required?, optional?, item?, fields?, note?, " ++
        "values?, unknown?}}, text}: the argument contract from the native schema or the " ++
        "helper's own check, and the result of each mode; an unknown part says unknown. " ++
        "tostring gives one line per part." },

    .{ "files", "files{path?:string|string[], glob?:string, depth?:integer (max depth; 1=direct children)} -> " ++
        "Collection ({rows, count, total, totals, more, qid, text}): list repo files and dirs. " ++
        "Chain :where{...}, :select{...}, :sort_by(...), :take(n), :agg(...), :read(), :edit{} on the returned Collection." },
    .{ "symbols", "symbols{kind?:\"defs\"|\"refs\"|\"callers\"|\"imports\"|\"calls\", " ++
        "path?:string|string[], into?:string, glob?:string, name?:string|string[], match?:string, " ++
        "body?:boolean, context?:integer, lang?:string} -> " ++
        "Collection ({rows, count, total, totals, more, qid, text}): " ++
        "DEFAULT for structured code search on ANY language (AST + fallback; skips comment/string noise). " ++
        "into=\"<dir|file>\" filters calls/imports/refs targeting that path (calls, callers " ++
        "and refs add target, via, target_path, target_kind and target_line; \"\"/0 when " ++
        "unresolved). " ++
        "body=true on defs prints N#tag bodies ready for edit{}; context=0..10 adds surrounding N#tag lines. " ++
        "Chain :where{...}, :select{...}, :sort_by(...), :take(n), :agg(...), :rename(\"new\") on the returned Collection." },
    .{ "db", "db{target?:\"session\"|\"project\"|\"planner\"|\"ymir\"|\"<id>\"|\"<repo_path.db>\", " ++
        "from?:\"sessions\"|\"runs\"|\"reports\"|\"handoffs\"|\"plans\"|\"backlog\"|\"lessons\"|\"commits\"|\"procs\", " ++
        "sql?:string, args?:any[], of?:string, schema?:boolean} -> " ++
        "Collection ({rows, count, more, qid?, columns?, text}): query SQLite DBs or structured entities. " ++
        "Chain :where{...}, :select{...}, :sort_by(...), :take(n), :agg(...) on the returned Collection. " ++
        "Use help{db=\"session\"|\"project\"|\"planner\"|\"ymir\"} or schema=true to inspect tables." },
    .{ "transcript", "transcript{id?:session or run id (\"session\": this one), " ++
        "role?:\"user\"|\"assistant\"|\"toolResult\", tool?:string, grep?:string, from?:integer, " ++
        "last?:integer, limit?:integer (50), project?:string} -> " ++
        "{items={{n, at, role, tool, text}}, more, source?, text}: a conversation's messages " ++
        "from its session.db agent_message (text: the message text and tool calls, thinking " ++
        "left out)." },

    .{ "workflow", "workflow.catalog{match?, tag?, tier?} | " ++
        "workflow.start|run{name|path|code, args?, inline?} | " ++
        "workflow.wait{ids, mail?, seconds?} | workflow.status{id?} | workflow.cancel{id} | " ++
        "workflow.handoff{id} | workflow.list{} | workflow.cleanup{} | " ++
        "workflow.resume{ref} | workflow.patch{run, code}." },
    .{ "workflow.catalog", "workflow.catalog{match?:string, tag?:string, " ++
        "tier?:\"project\"|\"user\"|\"bundled\"} -> {workflows, count, text}: lists available " ++
        ".zon/.lua workflows across 3 tiers (.ymir/workflows/ > ~/.ymir/workflows/ > bundled) " ++
        "with routing triggers (when), descriptions, tags, and targets." },
    .{ "workflow.start", "workflow.start{code?:string | path?:string | name?:string, " ++
        "args?:any, context?:table, inline?:boolean, idempotency_key?:string, " ++
        "source_revision?:string} -> " ++
        "{run:string, text:string}: main only; starts a durable 3-tier .zon/.lua workflow; " ++
        "its end comes as mail. Bundled Tier-3 .zon defaults (overridable in .ymir/workflows/):" ++
        prompts.NATIVE_WORKFLOW_ARGS ++ "\n  Common args: " ++
        prompts.NATIVE_ARGS_COMMON ++ "." },
    .{ "workflow.run", "workflow.run{code?:string | path?:string | name?:string, args?:any, " ++
        "inline?:boolean, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}: runs a durable 3-tier .zon/.lua workflow (inline=true runs " ++
        "stages inline)." },
    .{ "workflow.resume", "workflow.resume{ref:string} -> {run:string, text:string}: resumes " ++
        "a workflow run by id or name from its journal." },
    .{ "workflow.patch", "workflow.patch{run:string, code:string} -> " ++
        "{run:string, text:string}: patches a failed or paused workflow's Lua code and " ++
        "resumes it from its journal." },
    .{ "workflow.list", "workflow.list{ids?:string[], " ++
        "state?:\"queued\"|\"running\"|\"sleeping\"|\"done\"|\"failed\"|\"cancelled\"|\"died\"|" ++
        "\"live\"|\"ended\", match?:string, plan?:integer, step?:integer, merged?:boolean, " ++
        "has_worktree?:boolean, has_branch?:boolean, older_than?:string, tree?:boolean, " ++
        "orphans?:boolean, leftovers?:boolean, offset?:integer, limit?:integer} -> 2 values: " ++
        "rows, text: lists workflow and child runs." },
    .{ "workflow.status", "workflow.status{id?:string, activity?:boolean, brief?:boolean, " ++
        "minutes?:number (20)} -> {..., text}: returns status of `id`, or live progress when " ++
        "`id` is omitted or `activity=true`." },
    .{ "workflow.cancel", "workflow.cancel{id:string, force?:boolean, reason?:string} -> " ++
        "{text}: cancels a running workflow or child run." },
    .{ "workflow.wait", "workflow.wait{ids:string[], mail?:boolean, seconds?:number} -> " ++
        "{[id]={id, state, phase, reason, next?, since, report?, verdict?, verdict_by?, " ++
        "result?, text}, notice?, woke_by?, mail?}: waits until any listed run finishes " ++
        "(untimed, default 30, max 120); mail=true also wakes on mail." },
    .{ "workflow.handoff", "workflow.handoff{id?:string, name?:string, model?:string, " ++
        "effort?:\"low\"|\"medium\"|\"high\"|\"xhigh\", limit?:integer, give?:string, " ++
        "restart?:boolean|string, text?:string} -> {run, text} | {text}: read form (only `id`) " ++
        "returns the deterministic handoff packet; write forms apply model/effort/restart." },
    .{ "workflow.cleanup", "workflow.cleanup{ids?:string[] | filters?:table, dry?:boolean, " ++
        "expect?:integer, discard?:boolean} -> {runs, text}: cleans up finished worktrees." },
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
    .{ "mv", "mv{\"src\", \"dst\"} | " ++
        "mv{src=, dst=, force?, no_clobber?, dir?, dry?, expect?} -> " ++
        "{ok, op, paths, count, dry, text, error?}: cross-platform move/rename " ++
        "via Zig stdlib under write policy and sandbox on all descendants " ++
        "(flags: -f/--force, -n/--no-clobber, -v/--verbose, " ++
        "-T/--no-target-directory; -- stops flags)." },
    .{ "cp", "cp{\"-r\", \"src\", \"dst\"} | " ++
        "cp{src=, dst=, recursive?, archive?, force?, no_clobber?, " ++
        "dir?, dry?, expect?} -> {ok, op, paths, count, dry, text, error?}: " ++
        "cross-platform copy via Zig stdlib under read/write policy and " ++
        "sandbox on all descendants; -r preserves nested symlinks " ++
        "(flags: -r/-R/--recursive, -a/--archive, -f/--force, " ++
        "-n/--no-clobber, -P/--no-dereference, -p/--preserve, -v/--verbose, " ++
        "-T/--no-target-directory)." },
    .{ "mkdir", "mkdir{\"-p\", \"a/b\"} | " ++
        "mkdir{path|paths=, parents?, dir?, dry?, expect?} -> " ++
        "{ok, op, paths, count, dry, text, error?}: cross-platform directory " ++
        "creation via Zig stdlib under write policy and sandbox; with -p " ++
        "existing dirs are a no-op with count=0." },
    .{ "rm", "rm{\"-rf\", \"path\"} | " ++
        "rm{path|paths=, recursive?, force?, dir?, dry?, expect?} -> " ++
        "{ok, op, paths, count, dry, text, error?}: cross-platform file/dir " ++
        "removal via Zig stdlib under write policy and sandbox; refuses " ++
        "root/home/workspace paths and never follows symlinks." },
    .{ "chmod", "chmod{\"+x\", \"script.sh\"} | " ++
        "chmod{mode=\"0755\", path|paths=, recursive?, dir?, dry?, expect?} " ++
        "-> {ok, op, paths, count, dry, text, error?}: cross-platform " ++
        "permission updates via Zig stdlib under write policy " ++
        "(octal string \"0755\" or symbolic +x/-w/u+rw,go-w; " ++
        "flags: -R/--recursive, -v/--verbose)." },
    .{ "ln", "ln{\"-s\", \"target\", \"link\"} | " ++
        "ln{target=, link=, symbolic=true, force?, dir?, dry?, expect?} -> " ++
        "{ok, op, paths, count, dry, text, error?}: cross-platform symlink " ++
        "(-s; target is relative to link's directory) or hard link via Zig " ++
        "stdlib under policy and sandbox." },
    .{ "touch", "touch{\"a\", \"b\"} | " ++
        "touch{path|paths=, no_create?, dir?, dry?, expect?} -> " ++
        "{ok, op, paths, count, dry, text, error?}: create empty files or " ++
        "update timestamps without truncating content via Zig stdlib under " ++
        "write policy (flags: -c/--no-create, -v/--verbose)." },
    .{ "du", "du{\"-d\", 1, \"--exclude\", \".git\", \".\"} | " ++
        "du{path|paths=, depth?, summarize?, human?, all?, exclude?, dir?, " ++
        "expect?} -> {ok, op, total_bytes, human, entries={{path, bytes, " ++
        "files, dirs, depth, is_dir, human}}, count, truncated, text, " ++
        "error?}: streaming cross-platform disk usage without following " ++
        "symlinks (chain :where/:map/:take on .entries)." },
    .{ "sha256", "sha256{\"file1\", \"file2\"} | " ++
        "sha256{\"-c\", \"checksums.txt\"} | sha256{text=\"...\", check?} | " ++
        "sha256{path|paths=, check?=\"<64-hex>\"|bool|path} -> " ++
        "{ok, op, mode?, hash?, hashes?, entries={{path, hash?, expected?, " ++
        "bytes?, ok?}}, count, failed?, error?, text}: streaming SHA-256 " ++
        "digest and checksum verification (-c / check= returns ok=false, " ++
        "failed=N without throwing on mismatch)." },
    .{ "which", "which{\"zig\", \"rg\"} | which{cmd|cmds=, all?, dir?} -> " ++
        "{ok, found, op, path?, paths, entries={{name, found, path?, " ++
        "paths}}, count, error?, text}: cross-platform PATH executable " ++
        "lookup (read-only; returns ok=false, error=\"not found: ...\" " ++
        "without throwing)." },
    .{ "diff", "diff{\"-u\", \"a\", \"b\"} | " ++
        "diff{\"-U\", 3, \"-w\", \"a\", \"b\"} | diff{a|a_text=, " ++
        "b|b_text|text=, context?, brief?, ignore_space?, ignore_all_space?, " ++
        "ignore_case?} -> {ok, op, changed, equal, binary, added, removed, " ++
        "patch, text, error?}: cross-platform unified diff on files or " ++
        "strings (flags: -u/--unified, -U N, -q/--brief, -w, -b, -i; " ++
        "never throws on differences)." },
    .{ "tar", "tar{\"-tzf\", \"a.tgz\"} | " ++
        "tar{\"-xf\", \"a.tgz\", \"-C\", \"out\"} | " ++
        "tar{\"-czf\", \"out.tgz\", \"src\"} | tar{file=, " ++
        "list|extract|create=, path|paths?, dest?, strip?, gzip?, keep_old?, " ++
        "verbose?} -> {ok, op, mode, gzip?, entries?={{path, kind, size, " ++
        "mode, link_name?}}, count, total_bytes?, dry, text, error?}: " ++
        "cross-platform tar/tar.gz list, extract, and create (auto-gzip on " ++
        ".tgz/.tar.gz, '.' source, dest=-C, entry filters) with " ++
        "zip-slip/symlink blocking." },
    .{ "unzip", "unzip{\"-l\"|\"-v\"|\"--list\", \"a.zip\"} | " ++
        "unzip{\"a.zip\", \"-d\", \"out\"} | unzip{file=, list?, extract?, " ++
        "dest?, overwrite?, never_overwrite?, quiet?, path|paths?} -> " ++
        "{ok, op, mode, entries={{path, kind, size, compressed_size, " ++
        "is_dir}}, count, total_bytes, dry, text, error?}: cross-platform " ++
        "zip list and extract with entry filters and " ++
        "zip-slip/symlink/bomb blocking." },
    .{ "params", "params: the codemode call's optional \"params\" JSON value (object, array " ++
        "or scalar), decoded to Lua before the code runs; nil without one." },
    .{ "read", "read{path={...}} reads every file in one call (800 lines each, " ++
        "44 KiB in total, 84 KiB from a 180K window); " ++
        "read{path} whole up to 800 lines. read{path?:string, lines?:boolean|{a,b}|{{a,b},...}, " ++
        "offset?:integer, limit?:integer, whole?:boolean, json?:boolean, jsonl?:boolean, " ++
        "tail?:integer|boolean, match?:string, match_regex?:boolean, max_bytes?:integer, " ++
        "region?:integer|{line:integer, context?:integer}, symbol?:string, " ++
        "symbols?:string[], outline?:boolean, kinds?:string[], body?:boolean, " ++
        "skeleton?:boolean, callees?:boolean, callers?:boolean, " ++
        "paths?:string[]|qid, qid?:string} -> table " ++
        "({path, content, text, lines, total, first, last} | {path, items, total, text} | " ++
        "{items, paths, text} | {path, data, json, text} | {rows, items, text}). " ++
        "Bare read{path} reads whole file up to 800 lines." },
    .{ "edit", "edit{path, lines={a,b}, replace=...} after a read; line=N with before|after " ++
        "inserts; edits={...} applies disjoint pre-call ranges in any order (same snapshot; " ++
        "no sorting needed). write{}, formatters (zig fmt), and file-modifying run{} " ++
        "invalidate prior " ++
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
        "force?:boolean, dry?:boolean} | edit{path|paths|glob|qid, find:string, with:string, " ++
        "mode?:\"replace\"|\"steps\", regex?:boolean, kinds?:string[], max_files?:integer, " ++
        "expect?:integer, force?:boolean, dry?:boolean, huge?:boolean} | " ++
        "edit{path|paths|glob|qid, " ++
        "steps:{{find,with,regex?,kinds?}|{insert,before|after,last?,unless?}|{delete,...}}, " ++
        "mode?:\"replace\"|\"steps\", max_files?:integer, expect?:integer, force?:boolean, " ++
        "dry?:boolean, huge?:boolean} -> {ok, mode, files_changed, edits_applied, " ++
        "changed_paths, by_file, written, text}. Atomic per call; " ++
        "positional edits use inclusive lines from read{} (<=64/call); bulk replaces every match " ++
        "(single find/with needs no steps; expect? is optional & top-level only -- omit or preview " ++
        "with dry=true; a file >8 MiB needs huge=true); force=true accepts syntax-guard " ++
        "refusals." },
    .{ "grep", "grep{pattern:string|string[], path?:string|string[], glob?:string, " ++
        "regex?:boolean, icase?:boolean, extract?:boolean, multiline?:boolean, kinds?:{\"code\"|\"comment\"|\"string\"}, " ++
        "context?:integer, body?:boolean, binary?:boolean, huge?:boolean} -> " ++
        "Collection ({rows, count, total, totals, more, qid, paths, skipped?, text}): " ++
        "text/regex search with match/captures/named fields, multiline, kinds, and enclosing body=true. " ++
        "Skips binary files, and files >8 MiB in a folder; skipped counts them. binary=true " ++
        "searches binary files, 1 row/match with a short excerpt (no context/body/kinds/" ++
        "multiline); huge=true searches the files >8 MiB (no body/kinds/multiline). " ++
        "Chain :where{...}, :select{...}, :sort_by(...), :take(n), :agg(...), :read(), :edit{} on the returned Collection." },
    .{ "http", "http{url:string, " ++
        "method?:\"GET\"|\"POST\"|\"PUT\"|\"PATCH\"|\"DELETE\"|\"HEAD\", " ++
        "headers?:table, query?:table, body?:string, json?:any, " ++
        "body_kind?:\"none\"|\"text\"|\"json\"|\"form\", auth?:table, credentials?:table, " ++
        "credential_bindings?:table, timeout_ms?:integer (30000, max 120000), " ++
        "max_response_bytes?:integer (262144, max 4194304)} -> " ++
        "{ok, status, headers, body, json?, truncated, redacted, text}: vault-backed HTTPS " ++
        "with response redaction and r.json auto-parse (when untruncated JSON)." },
    .{ "img", "img{path?:string, paths?:string[], label?:string, labels?:string[], " ++
        "max_side?:integer (1568, max 2048), " ++
        "attach?:boolean (true; false for pure sample/palette/contrast), " ++
        "tile?:boolean|integer (default true; false or 1..6 caps auto-tiling; counts toward 6-image limit), " ++
        "crop?:{x,y,w,h,label?}, crops?:table[], " ++
        "compare?:{ref:string,actual:string,crop?:rect,ref_crop?:rect,actual_crop?:rect}, " ++
        "mode?:\"both\"|\"side_by_side\"|\"diff\"|\"metrics\", threshold?:integer (8), " ++
        "sample?:{{x=N,y=N}|{N,N},...}, " ++
        "contrast?:{fg:pt,bg:pt,label?}|table[], " ++
        "palette?:boolean|integer|{x?,y?,w?,h?,top?:integer (6)}} -> " ++
        "{images?[{path,width,height,orig_width,orig_height,mime,bytes,label,attached,crop?}], " ++
        "width?, height?, diff_pct?, mae?, ref_size?, actual_size?, changed_bbox?, " ++
        "changed_regions?[{x,y,w,h,diff_pct,pixels}], samples?, " ++
        "contrast?[{fg,bg,ratio,aa,aa_large,aaa,label?}], palette?, attached, text}: " ++
        "view/crop/compare images, sample exact pixel hex/RGBA, check WCAG contrast ratios " ++
        "(compositing fg alpha over bg), and extract dominant palette colors " ++
        "(sample/contrast points accept {x=N,y=N} or {x,y} tuples; sample/contrast/palette coords " ++
        "are in original image space; compare ROI crops return ROI-relative sizes & regions; " ++
        "crop composes with compare/sample/contrast/palette; pass tile=false when batching multiple " ++
        "img{} calls; max 6 images / 12 MiB per codemode call)." },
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
        "max, step, default, unit, input: \"slider\"|\"input\"|\"both\", " ++
        "presets: number[] (<=6); kind: \"choice\"|\"confirm\"|\"number\"|\"rank\"|\"text\"; " ++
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
    .{ "run", "run{cmd?:string | command?:string | argv?:string[] | cmds?:(string|string[])[], " ++
        "cwd?:string, dir?:string, env?:table, timeout?:integer, background?:boolean, job?:string, " ++
        "wait?:integer|boolean, kill?:boolean, status_only?:boolean, " ++
        "expect?:\"ok\"|\"any\"|\"fail\"} -> {ok, exit, state, text, stdout, tail, ms, job?}. " ++
        "stdout aliases text; cmds chains commands fail-fast in one job. " ++
        "Native fast-path for unambiguous reads; OS-neutral shell fallback for builds/tests." },
    .{ "signature", "signature(name:string) -> string: the call form of a tool or helper, its fields and " ++
        "what it returns. \"-> 2 values\" means several values, not a table: local a, b = " ++
        "f{...}." },
});

pub const STRUCTURED = std.StaticStringMap([]const u8).initComptime(.{
    .{ "run", "{text, stdout (alias of text), ok:boolean, exit:integer, ms:integer, timed_out:boolean, " ++
        "killed?:\"timeout\"|\"cancelled\", lines:integer, bytes:integer (the whole output), " ++
        "tail:string (its last 30 lines, at most 2 KB), spill?:string (the file with the " ++
        "whole output when text is cut: read{path=r.spill}), job?:string, " ++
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
                "pattern", "path",    "glob", "regex",  "extract", "multiline",
                "kinds",   "context", "body", "binary", "huge",
            },
            .required = &.{"pattern"},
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
    .{ "img", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "path",     "paths",   "label",    "labels",
                "max_side", "attach",  "tile",     "crop",
                "crops",    "compare", "mode",     "threshold",
                "sample",   "palette", "contrast",
            },
            .required = &.{},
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
                "cmd",     "command",    "argv", "cmds", "cwd",  "dir",         "env",
                "timeout", "background", "job",  "wait", "kill", "status_only", "expect",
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
            .fields = &.{ "path", "glob", "depth" },
            .required = &.{},
        },
    } } },
    .{ "symbols", Arguments{ .variants = &.{
        .{
            .fields = &.{ "kind", "path", "into", "glob", "name", "match", "body", "context", "lang" },
            .required = &.{},
        },
    } } },
    .{ "db", Arguments{ .variants = &.{
        .{
            .fields = &.{ "target", "from", "sql", "args", "of", "schema" },
            .required = &.{},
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
                "strategy", "handoff",    "base_branch", "from",     "rework",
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
                "strategy", "handoff",    "base_branch", "from",     "rework",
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
                "rework",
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
                "from",     "rework",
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
                "action", "code",            "name",            "args",
                "inline", "idempotency_key", "source_revision", "model",
                "effort", "models",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "action", "path",            "name",            "args",
                "inline", "idempotency_key", "source_revision", "model",
                "effort", "models",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{
                "action", "name",   "args",   "inline", "idempotency_key", "source_revision",
                "model",  "effort", "models",
            },
            .required = &.{"name"},
        },
        .{
            .fields = &.{ "action", "ref", "run", "id" },
            .required = &.{"ref"},
        },
        .{
            .fields = &.{ "action", "match", "tag", "tier" },
            .required = &.{},
        },
    } } },
    .{ "workflow.start", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "code",  "name",   "args",   "inline",  "idempotency_key", "source_revision",
                "model", "effort", "models", "context",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "path",  "name",   "args",   "inline",  "idempotency_key", "source_revision",
                "model", "effort", "models", "context",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{
                "name",  "args",   "inline", "idempotency_key", "source_revision",
                "model", "effort", "models", "context",
            },
            .required = &.{"name"},
        },
    } } },
    .{ "workflow.run", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "code",  "name",   "args",   "inline", "idempotency_key", "source_revision",
                "model", "effort", "models",
            },
            .required = &.{"code"},
        },
        .{
            .fields = &.{
                "path",  "name",   "args",   "inline", "idempotency_key", "source_revision",
                "model", "effort", "models",
            },
            .required = &.{"path"},
        },
        .{
            .fields = &.{
                "name",  "args",   "inline", "idempotency_key", "source_revision",
                "model", "effort", "models",
            },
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
    .{ "workflow.catalog", Arguments{ .variants = &.{
        .{
            .fields = &.{ "match", "tag", "tier" },
            .required = &.{},
        },
    } } },
    .{ "workflow.list", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "ids",     "state",        "match",      "plan",       "step",
                "merged",  "has_worktree", "has_branch", "older_than", "tree",
                "orphans", "leftovers",    "offset",     "limit",
            },
            .required = &.{},
        },
    } } },
    .{ "workflow.status", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "run", "activity", "brief", "minutes" },
            .required = &.{},
        },
    } } },
    .{ "workflow.cancel", Arguments{ .variants = &.{
        .{
            .fields = &.{ "id", "run", "force", "reason" },
            .required = &.{},
        },
    } } },
    .{ "workflow.wait", Arguments{ .variants = &.{
        .{
            .fields = &.{ "ids", "id", "run", "mail", "seconds", "timeout" },
            .required = &.{},
        },
    } } },
    .{ "workflow.handoff", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "id", "run", "name", "model", "effort", "limit", "give", "restart", "text",
            },
            .required = &.{},
        },
    } } },
    .{ "workflow.cleanup", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "ids",        "run",     "filters", "state",        "match",
                "plan",       "step",    "merged",  "has_worktree", "has_branch",
                "older_than", "tree",    "orphans", "leftovers",    "dry",
                "expect",     "discard",
            },
            .required = &.{},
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
    .{ "mv", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args", "dir", "dry",   "expect",     "always",
                "src",  "dst", "force", "no_clobber", "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "cp", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args",     "dir",       "dry",   "expect",     "always",  "src",
                "dst",      "recursive", "force", "no_clobber", "archive", "preserve",
                "no_deref", "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "mkdir", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args", "dir",   "dry",     "expect",  "always",
                "path", "paths", "parents", "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "rm", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args", "dir",   "dry",       "expect", "always",
                "path", "paths", "recursive", "force",  "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "chmod", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args", "dir",  "dry",   "expect",    "always",
                "mode", "path", "paths", "recursive", "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "ln", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args",    "dir",  "dry",      "expect", "always",
                "target",  "link", "symbolic", "force",  "no_deref",
                "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "touch", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args", "dir",   "dry",       "expect",  "always",
                "path", "paths", "no_create", "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "du", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args", "dir",     "dry",   "expect",    "always",
                "path", "paths",   "depth", "summarize", "human",
                "all",  "exclude",
            },
            .required = &.{},
        },
    } } },
    .{ "sha256", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args", "dir",   "dry",   "expect", "always",
                "path", "paths", "check", "text",
            },
            .required = &.{},
        },
    } } },
    .{ "which", Arguments{ .variants = &.{
        .{
            .fields = &.{ "args", "dir", "dry", "expect", "always", "cmd", "cmds", "all" },
            .required = &.{},
        },
    } } },
    .{ "diff", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args",    "dir",   "dry",          "expect",           "always",
                "a",       "b",     "a_text",       "b_text",           "text",
                "context", "brief", "ignore_space", "ignore_all_space", "ignore_case",
            },
            .required = &.{},
        },
    } } },
    .{ "tar", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args",  "dir",     "dry",      "expect",  "always", "file",
                "list",  "extract", "create",   "path",    "paths",  "dest",
                "strip", "gzip",    "keep_old", "verbose",
            },
            .required = &.{},
        },
    } } },
    .{ "unzip", Arguments{ .variants = &.{
        .{
            .fields = &.{
                "args",   "dir",       "dry",             "expect",
                "always", "file",      "list",            "extract",
                "dest",   "overwrite", "never_overwrite", "quiet",
                "path",   "paths",
            },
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
            "\"changed_paths\",\"by_file\",\"written\",\"mode\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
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
        \\    {"mode":"data","optional":["groups","qid","skipped","total","totals","truncated"],
        \\     "required":["rows","count","more","paths","mode","text"],
        \\     "shape":"table","when":"default (without context, expand, or body)"},
        \\    {"mode":"text","shape":"string","when":"with context, expand, or body"},
        \\    {"item":{"optional":["col","symbol","kind","last","def","before","after"],
        \\      "required":["path","line","text"]},"mode":"lines",
        \\      "optional":["total","paths","note"],"required":["items","rows","truncated","text"],
        \\      "shape":"table","when":"structured=true"},
        \\    {"item":{"optional":["line","label","signature","parent","depth","path","text"],
        \\      "required":["name","kind","first","last"]},"mode":"bodies",
        \\      "optional":["more","outside","note"],"required":["items","text"],
        \\      "shape":"table","when":"structured=true with body=true"}
        \\]
    },

    .{
        "pick",
        \\[
        \\    {"mode":"data","optional":["total","path"],"required":["items","shown","truncated","text"],"shape":"table","when":"always"}
        \\]
    },
    .{
        "files",
        "[{\"mode\":\"data\",\"optional\":[\"qid\",\"total\",\"totals\",\"issues\",\"partial\",\"truncated\"]," ++
            "\"required\":[\"rows\",\"count\",\"more\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "symbols",
        "[{\"mode\":\"data\",\"optional\":[\"qid\",\"total\",\"totals\",\"issues\",\"partial\",\"truncated\"]," ++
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
        "[" ++
            "{\"mode\":\"lines\",\"optional\":[\"total\",\"next\",\"more\",\"note\"]," ++
            "\"required\":[\"path\",\"first\",\"last\",\"lines\",\"content\",\"text\"]," ++
            "\"shape\":\"table\"," ++
            "\"when\":\"default or structured=true without symbol, symbols, kinds, body, " ++
            "outline or region\"}," ++
            "{\"mode\":\"unified\",\"optional\":[\"path\",\"first\",\"last\",\"total\"," ++
            "\"content\",\"lines\",\"data\",\"json\",\"rows\",\"items\",\"paths\",\"entries\"," ++
            "\"more\"]," ++
            "\"required\":[\"mode\",\"truncated\",\"text\"],\"shape\":\"table\"," ++
            "\"when\":\"unified options (whole, lines, json, jsonl, tail, match, paths, qid)\"}," ++
            "{\"item\":{\"optional\":[\"line\",\"label\",\"signature\",\"parent\",\"depth\"," ++
            "\"path\",\"text\"],\"required\":[\"name\",\"kind\",\"first\",\"last\"]}," ++
            "\"mode\":\"definitions\",\"optional\":[\"note\"]," ++
            "\"required\":[\"path\",\"items\",\"text\"],\"shape\":\"table\"," ++
            "\"when\":\"structured=true with symbol, outline or region\"}," ++
            "{\"item\":{\"optional\":[\"line\",\"label\",\"signature\",\"parent\",\"depth\"," ++
            "\"path\",\"text\"],\"required\":[\"name\",\"kind\",\"first\",\"last\"]}," ++
            "\"mode\":\"bodies\",\"optional\":[\"more\",\"ambiguous\",\"missing\",\"note\"]," ++
            "\"required\":[\"path\",\"items\",\"text\"],\"shape\":\"table\"," ++
            "\"when\":\"structured=true with symbols, or kinds and body=true\"}" ++
            "]",
    },
    .{
        "run",
        "[{\"mode\":\"run\",\"optional\":[\"tail\",\"killed\",\"spill\",\"job\"," ++
            "\"state\"],\"required\":[\"text\",\"ok\",\"exit\",\"ms\",\"timed_out\"," ++
            "\"lines\",\"bytes\",\"metadata\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "tests",
        \\[
        \\    {"mode":"report","optional":["kind","log","ms","error","stack","results","uncounted","ran","cached_tests","passed_names"],"required":["ok","passed","failed","skipped","cached","timed_out","exit_code","exit","failures","leaks","text"],"shape":"table","when":"always"}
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
        "workflow.catalog",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"workflows\",\"count\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.wait",
        "[{\"mode\":\"map\",\"optional\":[\"phase\",\"reason\",\"next\",\"since\",\"verdict\"," ++
            "\"verdict_by\",\"report\",\"result\"],\"required\":[\"id\",\"state\",\"status\"," ++
            "\"text\"],\"shape\":\"map\",\"when\":\"always\"}]",
    },
    .{
        "workflow.status",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.cancel",
        "[{\"mode\":\"data\",\"optional\":[],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.handoff",
        "[{\"mode\":\"data\",\"optional\":[\"run\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.list",
        "[{\"mode\":\"data\",\"optional\":[\"rows\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "workflow.cleanup",
        "[{\"mode\":\"data\",\"optional\":[\"runs\"],\"required\":[\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "http",
        "[{\"mode\":\"data\",\"optional\":[\"json\",\"truncated\",\"redacted\"]," ++
            "\"required\":[\"ok\",\"status\",\"headers\",\"body\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "img",
        "[{\"mode\":\"data\",\"optional\":[\"images\",\"diff_pct\",\"mae\",\"ref_size\"," ++
            "\"actual_size\",\"changed_bbox\",\"changed_regions\",\"width\",\"height\",\"samples\",\"palette\",\"contrast\"]," ++
            "\"required\":[\"attached\",\"text\"]," ++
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
    .{
        "mv",
        "[{\"mode\":\"data\",\"optional\":[\"error\"],\"required\":[\"ok\",\"op\",\"paths\"," ++
            "\"count\",\"dry\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "cp",
        "[{\"mode\":\"data\",\"optional\":[\"error\"],\"required\":[\"ok\",\"op\",\"paths\"," ++
            "\"count\",\"dry\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "mkdir",
        "[{\"mode\":\"data\",\"optional\":[\"error\"],\"required\":[\"ok\",\"op\",\"paths\"," ++
            "\"count\",\"dry\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "rm",
        "[{\"mode\":\"data\",\"optional\":[\"error\"],\"required\":[\"ok\",\"op\",\"paths\"," ++
            "\"count\",\"dry\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "chmod",
        "[{\"mode\":\"data\",\"optional\":[\"error\"],\"required\":[\"ok\",\"op\",\"paths\"," ++
            "\"count\",\"dry\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "ln",
        "[{\"mode\":\"data\",\"optional\":[\"error\"],\"required\":[\"ok\",\"op\",\"paths\"," ++
            "\"count\",\"dry\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "touch",
        "[{\"mode\":\"data\",\"optional\":[\"error\"],\"required\":[\"ok\",\"op\",\"paths\"," ++
            "\"count\",\"dry\",\"text\"],\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "du",
        "[{\"mode\":\"data\",\"optional\":[\"error\"]," ++
            "\"required\":[\"ok\",\"op\",\"total_bytes\"," ++
            "\"human\",\"entries\",\"count\",\"truncated\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "sha256",
        "[{\"mode\":\"data\"," ++
            "\"optional\":[\"hash\",\"hashes\",\"mode\",\"failed\",\"error\"]," ++
            "\"required\":[\"ok\",\"op\",\"entries\",\"count\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "which",
        "[{\"mode\":\"data\",\"optional\":[\"path\",\"error\"]," ++
            "\"required\":[\"ok\",\"found\",\"op\"," ++
            "\"paths\",\"entries\",\"count\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "diff",
        "[{\"mode\":\"data\",\"optional\":[\"error\"]," ++
            "\"required\":[\"ok\",\"op\",\"changed\",\"equal\",\"binary\"," ++
            "\"added\",\"removed\",\"patch\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "tar",
        "[{\"mode\":\"data\"," ++
            "\"optional\":[\"gzip\",\"entries\",\"total_bytes\",\"error\"]," ++
            "\"required\":[\"ok\",\"op\",\"mode\",\"count\",\"dry\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
    .{
        "unzip",
        "[{\"mode\":\"data\",\"optional\":[\"error\"]," ++
            "\"required\":[\"ok\",\"op\",\"mode\"," ++
            "\"entries\",\"count\",\"total_bytes\",\"dry\",\"text\"]," ++
            "\"shape\":\"table\",\"when\":\"always\"}]",
    },
});

pub const EXAMPLES = prompts.EXAMPLES;
pub const ARGS_OF = std.StaticStringMap([]const u8).initComptime(.{.{ "check", "check" }});
pub const TOOL_RETURNS_JSON =
    "[{\"mode\":\"text\",\"when\":\"default\",\"shape\":\"string\"},{\"mode\":\"data\",\"when\":\"structured=true\",\"shape\":\"table\",\"required\":[\"text\"],\"optional\":[\"metadata\",\"navigation\"]}]";
pub const UNKNOWN_RETURNS_JSON =
    "[{\"unknown\":true}]";
