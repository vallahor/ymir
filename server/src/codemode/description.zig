//! The codemode tool description that the model reads: the four agent forms (main, supervisor,
//! worker, oracle), built from fixed pieces in one order (docs 03b section 1).
//!
//! The bench numbers and the payload ceilings were measured with these bytes, so a change of a
//! text is a hypothesis to measure before it ships.
//! The outcome lines are those of the pieces on: `order` and `expect` (docs 03b section 7).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const outcome_pieces = @import("../harness/outcome_pieces.zig");
pub const PromptVariant = @import("../settings/table.zig").PromptVariant;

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
const HEAD_CALLS =
    \\Harness: codemode composes Ymir's native tools in bounded Lua 5.4. Native permissions and validation still apply. Calls can change files or start processes; this is not a transaction and completed effects are not rolled back.
    \\Calls and returns:
    \\  tools.NAME{field=value} returns text by default. tools.NAME(args,{structured=true}) returns tool-specific data, not a universal wrapper. Plain read: {path,first,last,total,lines}; symbol/outline/region read: {path,items={{name,first,last,path?}}} (no top-level lines/text); symbols or kinds+body add item.text; grep: {items={{path,line,col,text}},truncated}; other tools usually {text,metadata?,navigation?}. Call tools and helpers directly; a wrong field is named with the valid fields (a missing one before any effect). signature(name), contract(name): the full form.
    \\  Helpers have no tools. prefix and keep their own contracts: tests{packages?, names?, seconds?} -> r; text(r.text) prints the counts, each failure with its code, leaks and cache notes. Fields (r.ok, r.passed, r.ran, r.cached, r.failed, r.failures, r.leaks, r.log) are for decisions in the script. read_all(path) is a helper, not tools.read_all.
    \\  Call tools and helpers directly
;
/// The call-order clause of the head without the `order` piece.
pub const ORDER_FROM = "; independent calls already run in parallel, and a value is awaited " ++
    "only when the code uses it.";
/// The `order` piece: the explicit call order, in place of `ORDER_FROM`.
pub const ORDER = ". Calls run in script order. Only reads (read, grep, find, ls, lsp, scout, " ++
    "git, db) may start early; edits, commands, checks, tests and MCP calls wait for everything " ++
    "before them and do not start after an earlier failure.";

/// The head from the failures paragraph to the exploration lines.
const HEAD_FAILURES =
    \\
    \\Failures and effects: syntax errors run no code. An uncaught tool error stops the chunk; pcall catches the error, not its effects. Catch only understood failures: catch independent read-only misses with pcall; never replay earlier writes. Plain bash nonzero exits raise; structured bash nonzero exits return ok=false/exit without raising, but admission/refusal still raises. check/tests/headless can return diagnostics/test failures without raising: inspect results before dependent actions.
    \\Output: intermediate results are not printed automatically. Emit selected evidence with text(v) or return v. check returns ok, report, items: emit report, not only ok. Keep failures, completeness flags and log paths. Process structured data inside Lua; a truncated preview is not complete JSON. If cut, use its whole-output file if available; never repeat effects to recover output.
    \\
    \\Discover and edit:
    \\  File calls: tools.read{path, offset?, limit?, symbol?, outline?}; tools.edit{path, oldText, newText}; tools.write{path, content}. oldText must match once; include enough exact surrounding context. edits={{oldText,newText},...} validates ordered edits before writing that file.
    \\  Exploration: place not known yet (a concept, a keyword, a name with many uses): one tools.scout call returns the hits and the code they are in. A known path, symbol or line goes to read. Evidence already shown (a brief, an earlier scout) comes first: explore only gaps or changed files.
++ "\n  Scout: text(tools.scout{path=\"src\",queries={{id=\"h\",op=\"occurrences\"," ++
    "pattern=\"retry\"},{id=\"b\",op=\"body\",from=\"h\"},{id=\"d\",op=\"definition\"," ++
    "symbol=\"send\"}},view=\"full\"}) -- 1-8 queries; from= uses an earlier query's hits; " ++
    "ops: orient files symbols body occurrences references definition; literal pattern. " ++
    "Cite its rows (path:line); do not reread. By id: scout{recall=\"s3-ab\"} reprints; " ++
    "start scout={{clone=\"s3-ab\"}} hands it on.\n" ++
    \\
;
/// Only when an LSP server covers a project file type.
pub const LSP_LINE =
    \\  tools.lsp{action="definition"|"references"|"hover"|"symbols"|"diagnostics", path?, symbol?, line?, column?, query?}. LSP definition/references need a file path, not a folder.
    \\
;
/// Only when a tree-sitter grammar covers a project file type.
pub const TS_LINE =
    \\  Structure: tools.read{path="src/a.c",outline=true}, then symbols={"A","B"}; tools.read{path="src",symbol="main",callers=true}; refs{name="old_name",path="src"} for uses with enclosing definitions; region{path="src/a.c",line=12}; where{text="no such file",path="src"}.
    \\
;
/// The head from the search line to the end of the `Helpers (` line.
const HEAD_SEARCH =
    \\  Search: tools.grep{pattern="main",path="src",glob="*.c"}; structured items have path,line,col,text,symbol,kind; expand="definition" adds def={name,kind,first,last}. tools.ls{path="src"}; tools.find{path="src",pattern="*.c"} (skips hidden and ignored folders).
    \\  Repo: git{base?, rev?, range?, paths?, names?, log?, show="REV:PATH", blame={path,from?,to?}} returns text; hunks=true: patches; no stat/diff/patch/staged fields (index: tools.bash{command="git diff --cached"}). dir="/path/to/worktree" switches repositories. lessons{about?, file?, symbol?, topic?, limit?} returns text; lesson{topic, title?, symptom, cause, fix, cites?}; tools.skill{load|select|drop|deselect="name"}.
    \\  Symbol history: git{history={path, symbol, n?}} traces a definition from HEAD.
    \\  Ymir's own data (runs, events, mail, messages, plans, steps, criteria, entries, lessons, settings): query{from="runs", where={state="failed"}, select={"id","plan.title","error"}, limit=5} -> {rows,count,more,text}, no SQL, no schema lookup; contract("query"): fields. db{}: other databases.
    \\
    \\Examples:
    \\Edit and check: local p="src/a.c"; claim{paths={p}}; tools.edit{path=p,edits={{oldText="a = 1",newText="a = 2"},{oldText="a = 2",newText="a = 3"}}}; local ok,report=check{paths={p}}; text(report); if not ok then return end; text(tools.bash{command="<test>"})
    \\Small projection: local r=tools.grep({pattern="main",path="src"},{structured=true}); text(pick(r,{"path","line"}))
    \\
++ "\nRefactor: text(edit_files{glob=\"src/**/*.c\",steps={{find=[=[\\bold_name\\b]=]," ++
    "with=\"new_name\",regex=true,kinds={\"code\"}},{insert=\"#include <new.h>\"," ++
    "after=\"^[#]include \",last=true}}})\n" ++
    \\
    \\Repo state: text(git{})
    \\
    \\Shell to codemode (bash stays for builds, git commit/merge and project scripts):
    \\  cat/sed/head -> tools.read{path="src/a.c",offset=10,limit=31}; wc -l -> tools.read({path="src/a.c",limit=1},{structured=true}).total
    \\  tail/log waits -> tail{path="run.log",n=30,match="ERROR"}; wait_for{path="run.log",match="EXIT",seconds=120}; processes -> procs{match="X"}. match is literal unless regex=true. Prefer an owned job when a producer can fail.
    \\  Background command -> local j=tools.bash({command="sleep 9; make",background=true},{structured=true}).job; ...; local r=tools.bash({job=j,wait=120},{structured=true}) (r.state, r.exit, r.tail). Foreground bash defaults to 120 s; set timeout=N for longer work.
    \\  Build/test chain -> steps{{"build","make"},{"test","make test"}}; project tests -> tests{packages={"pkg"}} (inspect ok, failures, leaks and log).
++ "\n  Check, fmt, tests -> steps{filters={\"name\"}, base?=\"main\"} " ++
    "(stops on first failure; pass checks=\"from_run\" or checks=r to done{}).\n" ++
    \\  sqlite3 -> db{name="F",sql="SELECT ..."}.rows; session messages -> transcript{id="ID"}; jq -> read_json("f.json"), jsonl("f.jsonl"), json.decode(s).
    \\  Bulk -> review preview paths/counts; use expect=N justified by scope, not copied from total, instead of dry=true. Claims files; mismatch stops before writes.
    \\
    \\Lua:
++ "\n" ++
    "  Strings: regex, backslashes and multi-line text go in long brackets, as in " ++
    "[=[a\\.b]=]; text containing ]=] needs [==[...]==]. re.find/match/gmatch/gsub take " ++
    "regex (RE2-like: \\d \\w \\b (?:...); no lookaround or backreferences); string.* take " ++
    "Lua patterns (%d %w %s); fmt is string.format. No io, os, require or setmetatable. " ++
    "Also string.lines(s), json.encode, store(key,value), load(key).\n" ++
    "  Lua, not JS/Python/Go: not x, a ~= b, if c then ... elseif d then ... end, " ++
    "for _,v in ipairs(t) do ... end, for l in string.lines(s) do (one value per line), " ++
    "x = x + 1 (no +=), #t is a length, .. joins text (+ is only for numbers; " ++
    "tostring(v) for a boolean or nil), nil (no null), no continue (goto next ... ::next::), " ++
    "local a, b = f(). A field of a result goes inside the call: text(f(x).text), " ++
    "never text(f(x)).text.\n" ++
    "Helpers (\"-> a, b\": several values, not a table): pick, read_lines, around, outline, " ++
    "region, refs, where, check, claim, git, git_data, search, stacks, replace_all, tail, " ++
    "wait_for, procs; me(), parent(), children(), siblings(); db (read-only SELECT: project, " ++
    "session, planner, a session or run id), transcript{id}.";
/// The head with every optional line and the parallel-calls clause.
pub const DESC_HEAD =
    HEAD_CALLS ++ ORDER_FROM ++ HEAD_FAILURES ++ LSP_LINE ++ TS_LINE ++ HEAD_SEARCH;

/// Main sessions and supervisors only: an agent that cannot plan does not get it. It starts
/// with a line break: DESC_HEAD ends without one, and DESC_TAIL starts with one.
pub const DELEGATE =
    "\nFor isolated implementation, use start{} in its managed worktree; " ++
    "no manual git worktree add.\n" ++
    "Brief: base, scope, dependencies, limits, acceptance checks and report. For a " ++
    "multi-slice goal, main starts a supervisor with start{agent=\"supervisor\", ...} and " ++
    "passes the goal, cloned scout id and known facts; the supervisor plans, splits slices, " ++
    "briefs workers, reviews and integrates.\n" ++
    \\Pass the code you read in the brief to spare a reread.
    \\text(start{task=[=[<goal, scope, check, report>
    \\Evidence: <path:lines: what they show>
    \\First script: <next call>]=],name="<2-5 words>",scout={{clone="<scout id>"}}})
    \\No scout id: scout={{path="<file or folder>"}}, or name the files in the task: start runs their scout. scout_skip="<why>" only for a task with no checkout source.
    \\Use pushed mail; work or end turn. Wait only on explicit user wait or a blocking dependency with no useful work left; no polling. Verify acceptance, review and integration before closing a step.
    ;
pub const TAIL =
    "\n" ++
    "Coordination (implicit run, plan, step, parent; a refusal names the fix): " ++
    "plan{title,steps={{title,kind?,accept?,needs?,task?,scout_skip?}}} creates and starts " ++
    "the tasks; plan{step=N,state=?,brief=?} changes a step; plan{} shows. " ++
    "subagent.code|fix|investigate|design|docs|review{of=}|eval{of=}|specialist{name=} -> " ++
    "{run,role,text} (inline=true: stage checklist + schema, starts nothing); " ++
    "subagent.list|status|msg|cancel|wait. " ++
    "Alias: start{task,kind?,agent?,step?,of?,scout|scout_skip}.\n" ++
    "workflow.run|resume|patch (signature(\"workflow\")).\n" ++
    "done{status=pass|issues|blocked,summary,checks={{cmd,exit}|{n,pass}}}: your own work " ++
    "ends (never closes a step). " ++
    "deliver{verb,status,summary,checks?,result?}: main/oracle ends an inline stage.\n" ++
    \\close{step,checks="claimed"|{{n=1,pass=true},...}}: the owner closes a step (a check per criterion). review{verdict=approve|changes,text,step?}. Another plan: plan=ID.
    \\msg{to?=parent,text,call?,reply?,urgent?} (to an ended own child: resumes it). worker{id,cancel?|model?|brief?}. wait{ids?|mail=true}.
    \\Reads: query{from="steps"|"runs"|"mail"|...}. Also consult{question,handoff}, decisions, ask_user; checkpoint and rewind act after the script.
    ;
/// The end of the `Helpers (` line for a worker that must file a report.
pub const REPORT_HELPER = " Last: " ++
    "done{status=\"pass\"|\"issues\"|\"blocked\",summary,checks,issues,not_checked,red_green} " ++
    "files your result (a run that changed no files needs no checks).";

/// The head of the project's own lines (`.ymir/notes.json`, key `codemode`).
pub const PROJECT_HEAD = "\nShell to codemode in this project:";

/// The `expect` piece, before the other outcome lines.
pub const EXPECT = "Outcomes: every call and helper takes expect=\"ok\" (default), \"fail\" or " ++
    "\"any\". A failure the script does not read (r.ok, r.exit, check's ok) stops the run " ++
    "before the next call with effects; reads still run. expect=\"fail\" or \"any\" gives a " ++
    "raising call's error as its value. A call with always=true runs even after a stop (a " ++
    "restore).";

const REVERT = "Undo: local e=tools.edit({...},{structured=true}) ... e:revert(); or local " ++
    "m=mark{paths?={...}} ... revert(m) (every change since the mark, in reverse order). " ++
    "Hash-checked: a file changed by someone else is a conflict; created files are removed; " ++
    "no git needed. A restore after a failure: revert{m, always=true}.";

const TPL = "One call: verify, and in the same script read the failing lines if it fails: " ++
    "local r=tests{...}; if not r.ok then <read the failure ranges with offset/limit> end";

/// The agent the description is for (docs 03b section 1.2).
pub const Form = enum {
    main,
    orchestrator,
    worker,
    oracle,

    /// The agent can plan and delegate: it gets `DELEGATE`.
    fn plans(form: Form) bool {
        return switch (form) {
            .main, .orchestrator => true,
            .worker, .oracle => false,
        };
    }
};

/// What the description of one agent depends on.
pub const Options = struct {
    form: Form,
    variant: PromptVariant = .reference,
    /// The setting `codemode_preferred`; absent means on.
    preferred: bool = true,
    /// Codemode is the only tool sent (the tools mode `codemode`).
    tools_only: bool = false,
    powershell: bool = false,
    /// The project's shell-to-codemode lines, in their order.
    project_lines: []const []const u8 = &.{},
    /// An LSP server covers a project file type.
    lsp: bool = false,
    /// A tree-sitter grammar covers a project file type.
    tree_sitter: bool = false,
    /// The run must file a report: a worker only.
    report: bool = false,
    /// The outcome pieces on (`YMIR_OUTCOME`) select the order clause and outcome lines.
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
};

/// The codemode description, in `arena`. The order of the pieces: the preference head, the head
/// (its LSP and tree-sitter lines when the project has them), the report helper, the delegate
/// lines, the tail, the project lines, and the outcome lines.
pub fn build(arena: Allocator, options: Options) Allocator.Error![]const u8 {
    assert(!options.report or options.form == .worker);
    var out: std.ArrayList(u8) = .empty;
    if (options.preferred) {
        const head = if (options.variant == .batch_reads)
            (if (options.powershell) PREFERENCE_BATCH_POWERSHELL else PREFERENCE_BATCH)
        else
            (if (options.powershell) PREFERENCE_POWERSHELL else PREFERENCE_HEAD);
        try out.appendSlice(arena, head);
        if (!options.tools_only) try out.appendSlice(arena, DIRECT_CLAUSE);
        try out.appendSlice(arena, PREFERENCE_TAIL ++ "\n");
    }
    try out.appendSlice(arena, HEAD_CALLS);
    try out.appendSlice(arena, if (options.outcome.contains(.order)) ORDER else ORDER_FROM);
    if (options.variant == .exact_anchor) {
        try append_variant(
            &out,
            arena,
            HEAD_FAILURES,
            "oldText must match once; include enough exact surrounding context.",
            "Build oldText from the exact file bytes (including tabs and spaces), " ++
                "with enough unchanged context to match once.",
        );
    } else try out.appendSlice(arena, HEAD_FAILURES);
    if (options.lsp) try out.appendSlice(arena, LSP_LINE);
    if (options.tree_sitter) try out.appendSlice(arena, TS_LINE);
    switch (options.variant) {
        .ready_edit => try append_variant(
            &out,
            arena,
            HEAD_SEARCH,
            "Edit and check: local p=\"src/a.c\"; claim{paths={p}}; ",
            "Edit and check on a path ready for editing: local p=\"src/a.c\"; ",
        ),
        .scout_at_search => try append_variant(
            &out,
            arena,
            HEAD_SEARCH,
            "  Search: tools.grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
                "structured items have path,line,col,text,symbol,kind;",
            "  Search (a count, a file list, or a pattern in a known file; a place not " ++
                "known yet goes to scout): tools.grep{pattern=\"main\",path=\"src\"," ++
                "glob=\"*.c\"}; structured items have path,line,col,text,symbol,kind;",
        ),
        .shell_pairs => try append_variant(
            &out,
            arena,
            HEAD_SEARCH,
            "  cat/sed/head -> tools.read{path=\"src/a.c\",offset=10,limit=31}; " ++
                "wc -l -> tools.read({path=\"src/a.c\",limit=1},{structured=true}).total",
            "  cat/sed/head -> tools.read{path=\"src/a.c\",offset=10,limit=31}; " ++
                "wc -l -> tools.read({path=\"src/a.c\",limit=1},{structured=true}).total; " ++
                "grep/rg -> tools.grep or refs{name=\"X\",path=\"src\"}; " ++
                "find/ls -> tools.find, tools.ls; git log/diff/show -> git{}",
        ),
        .reference,
        .batch_reads,
        .exact_anchor,
        .check_in_edit_call,
        .guide_single_read,
        .shell_result,
        => try out.appendSlice(arena, HEAD_SEARCH),
    }
    if (options.powershell) {
        // Only rewrite built-in examples, not project-supplied text.
        var rendered = out.items;
        for ([_]struct { []const u8, []const u8 }{
            .{ "tools.bash", "tools.powershell" },
            .{ "Plain bash", "Plain powershell" },
            .{ "structured bash", "structured powershell" },
            .{ "bash stays", "powershell stays" },
            .{ "sleep 9; make", "Start-Sleep -Seconds 9; make" },
            .{ "Foreground bash", "Foreground powershell" },
        }) |pair| rendered = try std.mem.replaceOwned(u8, arena, rendered, pair[0], pair[1]);
        out = .fromOwnedSlice(rendered);
    }
    if (options.report) try out.appendSlice(arena, REPORT_HELPER);
    if (options.form.plans()) try out.appendSlice(arena, DELEGATE);
    try out.appendSlice(arena, TAIL);
    if (options.project_lines.len > 0) {
        try out.appendSlice(arena, PROJECT_HEAD);
        for (options.project_lines) |line| try out.print(arena, "\n  {s}", .{line});
    }
    if (options.outcome.contains(.expect)) try out.appendSlice(arena, "\n" ++ EXPECT);
    if (options.outcome.contains(.revert)) try out.appendSlice(arena, "\n" ++ REVERT);
    // With the guide on, it provides the template after an edit instead.
    if (options.outcome.contains(.tpl) and !options.outcome.contains(.guide)) {
        try out.appendSlice(arena, "\n" ++ TPL);
    }
    return out.items;
}

/// Fix the replacement span at build time; a missing or repeated anchor is an error.
fn append_variant(
    out: *std.ArrayList(u8),
    arena: Allocator,
    comptime original: []const u8,
    comptime old: []const u8,
    comptime new: []const u8,
) Allocator.Error!void {
    const adjusted = comptime changed: {
        @setEvalBranchQuota(20_000);
        assert(std.mem.count(u8, original, old) == 1);
        const first = std.mem.find(u8, original, old).?;
        break :changed original[0..first] ++ new ++ original[first + old.len ..];
    };
    try out.appendSlice(arena, adjusted);
}

/// The project's own notes, committed with the repo: its `codemode` lines end the description.
pub const NOTES_FILE = ".ymir/notes.json";
const NOTES_BYTES_MAX = 1024 * 1024;

/// The `codemode` lines of `<root>/.ymir/notes.json`, in `arena`. No file, a file that is not a
/// JSON object or no `codemode` array: none. An entry that is not a non-empty string is skipped.
pub fn project_lines(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
) Allocator.Error![]const []const u8 {
    const path = try std.fs.path.join(arena, &.{ root, NOTES_FILE });
    const data = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(NOTES_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        data,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (value != .object) return &.{};
    const lines = value.object.get("codemode") orelse return &.{};
    if (lines != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (lines.array.items) |item| {
        if (item != .string or item.string.len == 0) continue;
        try out.append(arena, item.string);
    }
    return out.items;
}

const testing = std.testing;

fn reference_contains_text(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("expected substring: {s}\nactual: {s}\n", .{ needle, haystack });
    return error.TestExpectedSubstring;
}

// reference: src/agent_core/payload_size_test.odin:30
test "reference: codemode payload failure contract" {
    const head = HEAD_CALLS ++ ORDER_FROM ++ HEAD_FAILURES ++ LSP_LINE ++ TS_LINE ++ HEAD_SEARCH;
    for ([_][]const u8{
        "Native permissions and validation still apply",
        "this is not a transaction and completed effects are not rolled back",
        "tools.NAME{field=value} returns text by default",
        "returns tool-specific data, not a universal wrapper",
        "symbol/outline/region read: {path,items=",
        "no top-level lines/text",
        "LSP definition/references need a file path, not a folder",
        "Helpers have no tools. prefix and keep their own contracts",
        "Call tools and helpers directly; a wrong field is named with the " ++
            "valid fields",
        "syntax errors run no code",
        "pcall catches the error, not its effects",
        "independent calls already run in parallel",
        "intermediate results are not printed automatically",
        "Keep failures, completeness flags and log paths",
        "a truncated preview is not complete JSON",
        "never repeat effects to recover output",
        "structured bash nonzero exits return ok=false/exit without raising, " ++
            "but admission/refusal still raises",
        "check/tests/headless can return diagnostics/test failures without " ++
            "raising: inspect results before dependent actions",
        "check returns ok, report, items: emit report, not only ok",
        "one tools.scout call returns the hits and the code they are in",
        "oldText must match once; include enough exact surrounding context.",
        "catch independent read-only misses with pcall; never replay earlier " ++
            "writes",
        "tools.read{path, offset?, limit?, symbol?, outline?}; " ++
            "tools.edit{path, oldText, newText}; tools.write{path, content}",
        "read_all(path) is a helper, not tools.read_all",
        "tests{packages?, names?, seconds?} -> r; text(r.text) prints the " ++
            "counts, each failure with its code, leaks and cache notes. Fields " ++
            "(r.ok, r.passed, r.ran, r.cached, r.failed, r.failures, r.leaks, " ++
            "r.log) are for decisions in the script.",
        "tools.lsp{action=\"definition\"|\"references\"|\"hover\"|\"symbols\"|\"diagnost" ++
            "ics\", path?, symbol?, line?, column?, query?}",
        "lessons{about?, file?, symbol?, topic?, limit?} returns text; " ++
            "lesson{topic, title?, symptom, cause, fix, cites?}",
        "long brackets, as in [=[a\\.b]=]",
        "no stat/diff/patch/staged fields",
        "text containing ]=] needs [==[...]==]",
        "signature(name), contract(name): the full form",
        "text(pick(r,{\"path\",\"line\"}))",
        "edits={{oldText,newText},...} validates ordered edits before writing " ++
            "that file",
        "dry=true",
        "expect=N justified by scope, not copied from total",
        "\nHelpers (",
    }) |contract| try reference_contains_text(head, contract);
    try reference_contains_text(TAIL, "verdict=approve|changes");
    for ([_][]const u8{
        "plan{title", "start{task", "done{status", "close{step", "review{verdict",
        "msg{to",     "worker{id",  "wait{ids",
    }) |form| try reference_contains_text(TAIL, form);
    try testing.expect(std.mem.find(u8, TAIL, "tools.ymir_") == null);
    try testing.expect(std.mem.find(u8, head, "a failure raises (a bash exit other than 0 too)") ==
        null);
    try testing.expect(std.mem.find(u8, head, "tools.bash{command=\"ls src\"}") == null);
}

/// The fixed project of the form tests: two project lines, a tree-sitter grammar, no LSP server.
const PROJECT_LINES = [_][]const u8{
    "zig build check -> check{}",
    \\rg PATTERN src -> tools.grep{pattern="PATTERN",path="src"}
};

fn expect_form(options: Options, expected: []const u8) !void {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.expectEqualStrings(expected, try build(state.allocator(), options));
}

// no reference test: git grep -n -F '+ is only for numbers' a0301b53d -- '*test*'
test "codemode description: plus is only for numbers" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const description = try build(state.allocator(), .{ .form = .main });
    const hint = "#t is a length, .. joins text (+ is only for numbers; " ++
        "tostring(v) for a boolean or nil)";
    try testing.expect(std.mem.find(u8, description, hint) != null);
}

// Reconstruct these snapshots from the catalog at a0301b53d, not from build().
test "codemode description: the main form equals the testdata bytes" {
    try expect_form(
        .{ .form = .main, .project_lines = &PROJECT_LINES, .tree_sitter = true },
        @embedFile("testdata/description_main.txt"),
    );
}

test "codemode description: the supervisor form equals the main form" {
    try expect_form(
        .{ .form = .orchestrator, .project_lines = &PROJECT_LINES, .tree_sitter = true },
        @embedFile("testdata/description_main.txt"),
    );
}

test "codemode description: main and supervisor forms name agent supervisor" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]Form{ .main, .orchestrator }) |form| {
        const text = try build(arena.allocator(), .{ .form = form });
        try testing.expect(std.mem.find(u8, text, "agent") != null);
        try testing.expect(std.mem.find(u8, text, "supervisor") != null);
    }
}

test "codemode description: the worker form has no delegate lines and has the report helper" {
    try expect_form(
        .{ .form = .worker, .project_lines = &PROJECT_LINES, .tree_sitter = true, .report = true },
        @embedFile("testdata/description_worker.txt"),
    );
}

test "codemode description: whole worker text with optional outcome lines" {
    const expected = @embedFile("testdata/description_worker_outcomes.txt");
    var options: Options = .{
        .form = .worker,
        .report = true,
        .project_lines = &PROJECT_LINES,
        .lsp = true,
        .tree_sitter = true,
        .outcome = .initMany(&.{ .order, .expect, .revert, .tpl }),
    };
    try expect_form(options, expected);

    options.outcome.insert(.guide);
    try expect_form(options, expected[0..std.mem.findScalarLast(u8, expected, '\n').?]);
}

test "codemode description: the oracle form has no delegate lines and no report helper" {
    try expect_form(
        .{ .form = .oracle, .project_lines = &PROJECT_LINES, .tree_sitter = true },
        @embedFile("testdata/description_oracle.txt"),
    );
}

test "codemode description: tools-only drops the direct clause; the LSP line without the tree-sitter line" {
    try expect_form(
        .{ .form = .oracle, .tools_only = true, .lsp = true },
        @embedFile("testdata/description_oracle_tools_only_lsp.txt"),
    );
}

test "codemode description: the preference off leaves out the first line only" {
    const main = @embedFile("testdata/description_main.txt");
    try expect_form(
        .{
            .form = .main,
            .preferred = false,
            .project_lines = &PROJECT_LINES,
            .tree_sitter = true,
        },
        main[std.mem.findScalar(u8, main, '\n').? + 1 ..],
    );
}

test "codemode description: without the order and expect pieces the parallel clause and no Outcomes line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const full = try build(arena, .{ .form = .oracle });
    const none = try build(arena, .{ .form = .oracle, .outcome = .empty });
    try testing.expect(std.mem.find(u8, full, ORDER) != null);
    try testing.expect(std.mem.endsWith(u8, full, "\n" ++ EXPECT));
    try testing.expect(std.mem.find(u8, none, ORDER) == null);
    try testing.expect(std.mem.find(u8, none, ORDER_FROM) != null);
    try testing.expect(std.mem.find(u8, none, EXPECT) == null);
    // Only those two pieces change the text.
    try testing.expectEqual(full.len - ORDER.len - 1 - EXPECT.len + ORDER_FROM.len, none.len);
}

// reference: src/agent_core/outcome_text_test.odin:7
test "codemode description: outcome pieces keep the exact clauses and order" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try build(arena, .{ .form = .main, .outcome = .empty });
    const tpl = "One call: verify, and in the same script read the failing lines if it fails: " ++
        "local r=tests{...}; if not r.ok then <read the failure ranges with offset/limit> end";
    const expect = "Outcomes: every call and helper takes expect=\"ok\" (default), \"fail\" or " ++
        "\"any\". A failure the script does not read (r.ok, r.exit, check's ok) stops the run " ++
        "before the next call with effects; reads still run. expect=\"fail\" or \"any\" gives a " ++
        "raising call's error as its value. A call with always=true runs even after a stop (a " ++
        "restore).";
    const revert = "Undo: local e=tools.edit({...},{structured=true}) ... e:revert(); or local " ++
        "m=mark{paths?={...}} ... revert(m) (every change since the mark, in reverse order). " ++
        "Hash-checked: a file changed by someone else is a conflict; created files are removed; " ++
        "no git needed. A restore after a failure: revert{m, always=true}.";
    const cases = [_]struct { pieces: outcome_pieces.Pieces, suffix: []const u8 }{
        .{ .pieces = .empty, .suffix = "" },
        .{ .pieces = .init(.{ .ctx = true, .pass = true, .dedupe = true }), .suffix = "" },
        .{ .pieces = .initOne(.tpl), .suffix = "\n" ++ tpl },
        .{ .pieces = .initOne(.expect), .suffix = "\n" ++ expect },
        .{
            .pieces = .init(.{ .expect = true, .tpl = true }),
            .suffix = "\n" ++ expect ++ "\n" ++ tpl,
        },
        .{ .pieces = .init(.{ .tpl = true, .guide = true }), .suffix = "" },
        .{
            .pieces = .init(.{ .expect = true, .tpl = true, .guide = true }),
            .suffix = "\n" ++ expect,
        },
        .{ .pieces = .initOne(.revert), .suffix = "\n" ++ revert },
        .{ .pieces = .init(.{ .@"resume" = true, .composite = true }), .suffix = "" },
        .{ .pieces = .init(.{ .revert = true, .@"resume" = true }), .suffix = "\n" ++ revert },
    };
    for (cases) |case| {
        const expected = try std.mem.concat(arena, u8, &.{ base, case.suffix });
        const actual = try build(arena, .{ .form = .main, .outcome = case.pieces });
        try testing.expectEqualStrings(expected, actual);
    }
    const old_order = "; independent calls already run in parallel, and a value is awaited " ++
        "only when the code uses it.";
    const ordered = try build(arena, .{ .form = .main, .outcome = .initOne(.order) });
    const new_order = "Call tools and helpers directly. Calls run in script order. Only reads";
    try testing.expect(std.mem.find(u8, ordered, new_order) != null);
    try testing.expect(std.mem.find(u8, ordered, old_order) == null);
    try testing.expect(std.mem.find(u8, base, old_order) != null);
}

test "codemode description: the project lines are the codemode strings of .ymir/notes.json" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // No file: none.
    try testing.expectEqual(@as(usize, 0), (try project_lines(arena, testing.io, root)).len);
    try tmp.dir.createDirPath(testing.io, ".ymir");
    // Not JSON: none.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = NOTES_FILE, .data = "{codemode:" });
    try testing.expectEqual(@as(usize, 0), (try project_lines(arena, testing.io, root)).len);
    // An entry that is not a non-empty string is skipped; the other keys do not count.
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = NOTES_FILE,
            .data = "{\"focus\":[\"docs\"],\"codemode\":[\"a -> b{}\",3,\"\",\"c -> d{}\"]}",
        },
    );
    const lines = try project_lines(arena, testing.io, root);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("a -> b{}", lines[0]);
    try testing.expectEqualStrings("c -> d{}", lines[1]);
}

test "orch-flow: codemode description names inline=true and deliver once" {
    try testing.expect(std.mem.find(u8, TAIL, "inline=true") != null);
    try testing.expect(std.mem.find(u8, TAIL, "deliver{") != null);
}
