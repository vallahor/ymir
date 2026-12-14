//! The codemode tool description that the model reads: the four agent forms (main, orchestrator,
//! subagent, oracle), built from fixed pieces in one order (docs 03b section 1).
//!
//! The bench numbers and the payload ceilings were measured with these bytes, so a change of a
//! text is a hypothesis to measure before it ships.
//! The outcome lines are those of the pieces on: `order` and `expect` (docs 03b section 7).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const outcome_pieces = @import("../harness/outcome_pieces.zig");
pub const PromptVariant = @import("../settings/table.zig").PromptVariant;
const prompts = @import("../prompts/codemode.zig");

pub const PREFERENCE_HEAD = prompts.PREFERENCE_HEAD;
pub const PREFERENCE_BATCH = prompts.PREFERENCE_BATCH;
pub const PREFERENCE_POWERSHELL = prompts.PREFERENCE_POWERSHELL;
pub const PREFERENCE_BATCH_POWERSHELL = prompts.PREFERENCE_BATCH_POWERSHELL;
pub const DIRECT_CLAUSE = prompts.DIRECT_CLAUSE;
pub const PREFERENCE_TAIL = prompts.PREFERENCE_TAIL;
pub const BASH_PREFERENCE = prompts.BASH_PREFERENCE;

const HEAD_CALLS = prompts.HEAD_CALLS;
const HEAD_CALLS_RO = prompts.HEAD_CALLS_RO;
const HEAD_CALLS_LEAN = prompts.HEAD_CALLS_LEAN;
const HEAD_CALLS_RO_LEAN = prompts.HEAD_CALLS_RO_LEAN;
pub const ORDER_FROM = prompts.ORDER_FROM;
pub const ORDER = prompts.ORDER;
const HEAD_FAILURES = prompts.HEAD_FAILURES;
const HEAD_FAILURES_RO = prompts.HEAD_FAILURES_RO;
const HEAD_FAILURES_LEAN = prompts.HEAD_FAILURES_LEAN;
const HEAD_FAILURES_RO_LEAN = prompts.HEAD_FAILURES_RO_LEAN;
pub const SCOUT_CLONE_HANDOFF = prompts.SCOUT_CLONE_HANDOFF;
pub const LSP_LINE = prompts.LSP_LINE;
pub const TS_LINE = prompts.TS_LINE;
const HEAD_SEARCH = prompts.HEAD_SEARCH;
const HEAD_SEARCH_RO = prompts.HEAD_SEARCH_RO;
const HEAD_SEARCH_LEAN = prompts.HEAD_SEARCH_LEAN;
const HEAD_SEARCH_RO_LEAN = prompts.HEAD_SEARCH_RO_LEAN;
pub const DESC_HEAD = prompts.DESC_HEAD;
pub const DELEGATE = prompts.DELEGATE;
pub const DELEGATE_ORCHESTRATOR = prompts.DELEGATE_ORCHESTRATOR;
pub const TAIL = prompts.TAIL;
pub const MAIN_RESTRICTED_TAIL = prompts.MAIN_RESTRICTED_TAIL;
pub const ORCHESTRATOR_TAIL = prompts.ORCHESTRATOR_TAIL;
pub const SUBAGENT_TAIL = prompts.SUBAGENT_TAIL;
pub const SUBAGENT_TAIL_REPORT = prompts.SUBAGENT_TAIL_REPORT;
pub const ORACLE_TAIL = prompts.ORACLE_TAIL;
pub const REPORT_HELPER = prompts.REPORT_HELPER;
pub const PROJECT_HEAD = prompts.PROJECT_HEAD;
pub const EXPECT = prompts.EXPECT;
const REVERT = prompts.REVERT;
pub const EXPECT_LEAN = prompts.EXPECT_LEAN;
const REVERT_LEAN = prompts.REVERT_LEAN;
const TPL = prompts.TPL;
/// The agent the description is for (docs 03b section 1.2).
pub const Form = enum {
    main,
    orchestrator,
    subagent,
    oracle,

    /// The agent can plan and delegate: it gets `DELEGATE`.
    pub fn plans(form: Form) bool {
        return switch (form) {
            .main, .orchestrator => true,
            .subagent, .oracle => false,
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
    /// The run must file a report: a subagent only.
    report: bool = false,
    /// The outcome pieces on (`YMIR_OUTCOME`) select the order clause and outcome lines.
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
    /// Whether the active tool catalog exposes `subagent` delegation. Null follows `form.plans()`.
    subagent_available: ?bool = null,
    /// Whether the active tool catalog exposes `commitment`. Null follows `form.plans()`.
    commitment_available: ?bool = null,
    /// Whether the role/catalog can edit or write files. `form == .oracle` implies read-only.
    can_edit: bool = true,

    pub fn can_delegate(options: Options) bool {
        return options.subagent_available orelse options.form.plans();
    }

    pub fn allows_edit(options: Options) bool {
        return options.can_edit and options.form != .oracle;
    }
};

/// The codemode description, in `arena`. The order of the pieces: the preference head, the head
/// (its LSP and tree-sitter lines when the project has them), the delegate lines (when eligible),
/// the role tail, the project lines, and the outcome lines.
pub fn build(arena: Allocator, options: Options) Allocator.Error![]const u8 {
    assert(!options.report or options.form == .subagent);
    const editable = options.allows_edit();
    if (options.variant == .direct) return build_direct(arena, options, editable);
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
    const lean = options.variant == .lean;
    try out.appendSlice(arena, if (lean)
        (if (editable) HEAD_CALLS_LEAN else HEAD_CALLS_RO_LEAN)
    else
        (if (editable) HEAD_CALLS else HEAD_CALLS_RO));
    try out.appendSlice(arena, if (options.outcome.contains(.order)) ORDER else ORDER_FROM);
    if (lean) {
        try out.appendSlice(arena, if (editable) HEAD_FAILURES_LEAN else HEAD_FAILURES_RO_LEAN);
    } else if (editable and options.variant == .exact_anchor) {
        try append_variant(
            &out,
            arena,
            HEAD_FAILURES,
            "inclusive lines from read{};",
            "Build old from the exact file bytes (including tabs and spaces), " ++
                "with enough unchanged context to match once.",
        );
    } else try out.appendSlice(arena, if (editable) HEAD_FAILURES else HEAD_FAILURES_RO);
    if (options.can_delegate()) try out.appendSlice(arena, SCOUT_CLONE_HANDOFF);
    try out.appendSlice(arena, ".\n");
    if (options.lsp) try out.appendSlice(arena, LSP_LINE);
    if (options.tree_sitter) try out.appendSlice(arena, TS_LINE);
    if (editable) {
        switch (options.variant) {
            .ready_edit => try append_variant(
                &out,
                arena,
                HEAD_SEARCH,
                "Edit and check: local p=\"src/a.c\"; ",
                "Edit and check on a path ready for editing: local p=\"src/a.c\"; ",
            ),
            .scout_at_search => try append_variant(
                &out,
                arena,
                HEAD_SEARCH,
                "  Search: grep{pattern?|patterns?, path?, glob?, ext?, regex?, literal?, " ++
                    "case?=\"smart\"|\"sensitive\"|\"insensitive\", count?, limit?, depth?, " ++
                    "context?, expand?, body?} -> {rows,paths,qid,total,text}",
                "  Search (a count, a file list, or a pattern in a known file; an unknown " ++
                    "place goes to query{}): grep{pattern?|patterns?, path?, glob?, ext?, " ++
                    "regex?, literal?, case?=\"smart\"|\"sensitive\"|\"insensitive\", count?, " ++
                    "limit?, depth?, context?, expand?, body?} -> " ++
                    "{rows,paths,qid,total,text}",
            ),
            .shell_pairs => try append_variant(
                &out,
                arena,
                HEAD_SEARCH,
                "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
                    "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total",
                "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
                    "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total; " ++
                    "grep/rg -> grep{} or query{from=\"refs\",path=\"src\",where={name=\"X\"}}; " ++
                    "find/ls -> grep{path=\"src\",glob=\"*.c\"}; git log/diff/show -> git{}",
            ),
            .reference,
            .batch_reads,
            .exact_anchor,
            .check_in_edit_call,
            .guide_single_read,
            .shell_result,
            => try out.appendSlice(arena, HEAD_SEARCH),
            .lean => try out.appendSlice(arena, HEAD_SEARCH_LEAN),
            .direct => unreachable,
        }
    } else {
        switch (options.variant) {
            .scout_at_search => try append_variant(
                &out,
                arena,
                HEAD_SEARCH_RO,
                "context?, expand?, body?} -> {rows,paths,qid,total,text}",
                "  Search (a count, a file list, or a pattern in a known file; an unknown " ++
                    "place goes to query{}): grep{pattern?|patterns?, path?, glob?, ext?, " ++
                    "regex?, literal?, case?=\"smart\"|\"sensitive\"|\"insensitive\", count?, " ++
                    "limit?, depth?, context?, expand?, body?} -> " ++
                    "{rows,paths,qid,total,text}",
            ),
            .shell_pairs => try append_variant(
                &out,
                arena,
                HEAD_SEARCH_RO,
                "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
                    "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total",
                "  cat/sed/head -> read{path=\"src/a.c\",lines={10,40}}; " ++
                    "wc -l -> read({path=\"src/a.c\",limit=1},{structured=true}).total; " ++
                    "grep/rg -> grep{} or query{from=\"refs\",path=\"src\",where={name=\"X\"}}; " ++
                    "find/ls -> grep{path=\"src\",glob=\"*.c\"}; git log/diff/show -> git{}",
            ),
            .reference,
            .batch_reads,
            .ready_edit,
            .exact_anchor,
            .check_in_edit_call,
            .guide_single_read,
            .shell_result,
            => try out.appendSlice(arena, HEAD_SEARCH_RO),
            .lean => try out.appendSlice(arena, HEAD_SEARCH_RO_LEAN),
            .direct => unreachable,
        }
    }
    if (options.powershell) {
        var rendered = out.items;
        for ([_]struct { []const u8, []const u8 }{
            .{ "sleep 9; make", "Start-Sleep -Seconds 9; make" },
        }) |pair| rendered = try std.mem.replaceOwned(u8, arena, rendered, pair[0], pair[1]);
        out = .fromOwnedSlice(rendered);
    }
    switch (options.form) {
        .main => {
            if (options.can_delegate()) {
                try out.appendSlice(arena, DELEGATE);
                try out.appendSlice(arena, TAIL);
            } else {
                try out.appendSlice(arena, MAIN_RESTRICTED_TAIL);
            }
        },
        .orchestrator => {
            if (options.can_delegate()) {
                try out.appendSlice(arena, DELEGATE_ORCHESTRATOR);
                try out.appendSlice(arena, ORCHESTRATOR_TAIL);
            } else {
                try out.appendSlice(arena, SUBAGENT_TAIL_REPORT);
            }
        },
        .subagent => {
            if (options.report) {
                try out.appendSlice(arena, SUBAGENT_TAIL_REPORT);
            } else {
                try out.appendSlice(arena, SUBAGENT_TAIL);
            }
        },
        .oracle => try out.appendSlice(arena, ORACLE_TAIL),
    }
    if (options.project_lines.len > 0) {
        try out.appendSlice(arena, PROJECT_HEAD);
        for (options.project_lines) |line| try out.print(arena, "\n  {s}", .{line});
    }
    if (options.outcome.contains(.expect)) {
        try out.appendSlice(arena, if (lean) "\n" ++ EXPECT_LEAN else "\n" ++ EXPECT);
    }
    if (editable and outcome_pieces.revert_on(options.outcome)) {
        try out.appendSlice(arena, if (lean) "\n" ++ REVERT_LEAN else "\n" ++ REVERT);
    }
    // With the guide on, it provides the template after an edit instead.
    if (options.outcome.contains(.tpl) and !options.outcome.contains(.guide)) {
        try out.appendSlice(arena, "\n" ++ TPL);
    }
    return out.items;
}

fn build_direct(
    arena: Allocator,
    options: Options,
    editable: bool,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prompts.DIRECT_INTRO);
    try out.appendSlice(
        arena,
        if (editable) prompts.DIRECT_PATTERNS_EDIT else prompts.DIRECT_PATTERNS_RO,
    );
    try out.appendSlice(
        arena,
        if (editable) prompts.DIRECT_CORE_EDIT else prompts.DIRECT_CORE_RO,
    );
    try out.appendSlice(arena, prompts.DIRECT_JIT);
    switch (options.form) {
        .main => {
            if (options.can_delegate()) {
                try out.appendSlice(arena, prompts.DIRECT_DELEGATE_MAIN);
            } else {
                try out.appendSlice(arena, prompts.DIRECT_MAIN_RESTRICTED);
            }
        },
        .orchestrator => {
            if (options.can_delegate()) {
                try out.appendSlice(arena, prompts.DIRECT_DELEGATE_ORCHESTRATOR);
            } else {
                try out.appendSlice(arena, prompts.DIRECT_SUBAGENT_REPORT);
            }
        },
        .subagent => {
            try out.appendSlice(
                arena,
                if (options.report) prompts.DIRECT_SUBAGENT_REPORT else prompts.DIRECT_SUBAGENT,
            );
        },
        .oracle => try out.appendSlice(arena, prompts.DIRECT_ORACLE),
    }
    if (options.project_lines.len > 0) {
        try out.appendSlice(arena, PROJECT_HEAD);
        for (options.project_lines) |line| try out.print(arena, "\n  {s}", .{line});
    }
    return out.items;
}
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
    const head = DESC_HEAD;
    for ([_][]const u8{
        "Native permissions and validation still apply",
        "this is not a transaction and completed effects are not rolled back",
        "call built-ins directly as bare globals",
        "returns tool-specific data, not a universal wrapper",
        "symbol/outline/region read: {path,items=",
        "no top-level lines/text",
        "LSP definition/references need a file path, not a folder",
        "A wrong field is named with the valid fields",
        "syntax errors run no code",
        "pcall catches the error, not its effects",
        "independent calls already run in parallel",
        "intermediate results are not printed automatically",
        "Keep failures, completeness flags and log paths",
        "a truncated preview is not complete JSON",
        "never repeat effects to recover output",
        "structured run{} nonzero exits return ok=false/exit without raising, " ++
            "but admission/refusal still raises",
        "check/tests/headless can return diagnostics/test failures without " ++
            "raising: inspect results before dependent actions",
        "local ok, report, items = check{paths?={...}} returns 3 values (NOT a table): " ++
            "emit report, not only ok",
        "Positional edits use inclusive line numbers from read{};",
        "catch independent read-only misses with pcall; never replay earlier " ++
            "writes",
        "read{path, lines?={a,b}|{{a,b}}, offset?, limit?, whole?, json?, jsonl?, " ++
            "tail?, match?, region?, symbol?, symbols?, outline?, paths?, qid?}",
        "multi-file edit{glob|paths|qid, find, with, regex?, kinds?, steps?, expect?}",
        "write{path, content|append}",
        "grep{pattern?|patterns?, path?, glob?, regex?, literal?, limit?, depth?, context?, " ++
            "expand?, body?} -> {rows,paths,qid,total,text}",
        "body=true returns those definitions whole, in the same call",
        "run{cmd=..., argv?, timeout?, background?, job?, wait?}",
        "http{method?, url, headers?, body?, auth?, credential_bindings?}",
        "mcp.<server>.<tool>{...}",
        "help(\"...\") searches built-ins, MCP tools, recipes, glossary, and rules",
        "recipe.list|save|load|run",
        "continue{run=\"rN\"} (sole statement) resumes paused wait scripts with locals intact",
        "tests{packages?, names?, seconds?} -> r; text(r.text) prints the " ++
            "counts, each failure with its code, leaks and cache notes. Fields " ++
            "(r.ok, r.passed, r.ran, r.cached, r.failed, r.failures, r.leaks, " ++
            "r.log) are for decisions in the script.",
        "lsp{action=\"definition\"|\"references\"|\"hover\"|\"symbols\"|\"diagnost" ++
            "ics\", path?, symbol?, line?, column?, query?}",
        "lessons{about?, file?, symbol?, topic?, limit?} returns text; " ++
            "lesson{topic, title?, symptom, cause, fix, cites?}",
        "long brackets [=[a\\.b]=]",
        "text/print(a, b, ...) take any types (no tostring)",
        "fmt(\"%s %v\", ...)",
        "text_result works with ..",
        "git{staged=true,hunks=true}",
        "git.status|diff|log|show|blame|branches|tags|stashes|add|commit|switch|branch|" ++
            "tag|stash|merge|rebase|cherry_pick|restore|reset|fetch|pull|push|rev_parse|rm|mv",
        "pr{} / pr.<verb>{}",
        "issue{} / issue.<verb>{}",
        "[==[...]==]",
        "text(pick(r,{\"path\",\"line\"}))",
        "edits validates ordered edits before writing that file",
        "dry=true",
        "expect=N justified by scope, not copied from total",
        "\nHelpers (",
    }) |contract| try reference_contains_text(head, contract);
    try testing.expect(std.mem.find(u8, head, "full?") == null);
    for ([_][]const u8{
        "plan{step",
        "subagent.code",
        "deliver{status=",
        "msg{to",
        "subagent.list|status{id}|msg|cancel{id}|wait{ids}|handoff{id}|cleanup",
        "wait{mail=true}",
    }) |form| try reference_contains_text(TAIL, form);
    try reference_contains_text(ORCHESTRATOR_TAIL, "done{status");
    try reference_contains_text(SUBAGENT_TAIL_REPORT, "done{status");
    try testing.expect(std.mem.find(u8, DELEGATE, "subagent.code{fix=\"#N\"}") != null);
    for ([_][]const u8{
        "tools.",
    }) |forbidden| {
        try testing.expect(std.mem.find(u8, head, forbidden) == null);
        try testing.expect(std.mem.find(u8, TAIL, forbidden) == null);
        try testing.expect(std.mem.find(u8, SUBAGENT_TAIL, forbidden) == null);
        try testing.expect(std.mem.find(u8, DELEGATE, forbidden) == null);
    }
    try testing.expect(std.mem.find(u8, head, "a failure raises (a bash exit other than 0 too)") ==
        null);
    try testing.expect(std.mem.find(u8, head, "git diff --cached") == null);
    try testing.expect(std.mem.find(u8, head, "git commit/merge") == null);
}

/// The fixed project of the form tests: two project lines, a tree-sitter grammar, no LSP server.
const PROJECT_LINES = [_][]const u8{
    "zig build check -> check{}",
    \\rg PATTERN src -> grep{pattern="PATTERN",path="src"}
};

test "codemode description: role forms gate delegation and report helper" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const main = try build(arena, .{
        .form = .main,
        .project_lines = &PROJECT_LINES,
        .tree_sitter = true,
    });
    const orch = try build(arena, .{
        .form = .orchestrator,
        .project_lines = &PROJECT_LINES,
        .tree_sitter = true,
    });
    try testing.expect(!std.mem.eql(u8, main, orch));
    try testing.expect(std.mem.find(u8, main, DELEGATE) != null);
    try testing.expect(std.mem.find(u8, main, "subagent.code") != null);
    try testing.expect(std.mem.find(u8, main, REPORT_HELPER) == null);
    try testing.expect(std.mem.find(u8, main, PROJECT_HEAD) != null);
    for (PROJECT_LINES) |line| try testing.expect(std.mem.find(u8, main, line) != null);
    try testing.expect(std.mem.find(u8, orch, DELEGATE_ORCHESTRATOR) != null);
    try testing.expect(std.mem.find(u8, orch, REPORT_HELPER) != null);

    const subagent_report = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.find(u8, subagent_report, DELEGATE) == null);
    try testing.expect(std.mem.find(u8, subagent_report, REPORT_HELPER) != null);
    try testing.expect(std.mem.find(u8, subagent_report, PROJECT_HEAD) == null);

    const subagent_plain = try build(arena, .{ .form = .subagent });
    const oracle = try build(arena, .{ .form = .oracle });
    try testing.expect(!std.mem.eql(u8, subagent_plain, oracle));
    try testing.expect(std.mem.find(u8, oracle, DELEGATE) == null);
    try testing.expect(std.mem.find(u8, oracle, REPORT_HELPER) == null);
}

test "codemode description: preference toggle adds or removes only the first line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const on = try build(arena, .{ .form = .main, .preferred = true, .tree_sitter = true });
    const off = try build(arena, .{ .form = .main, .preferred = false, .tree_sitter = true });
    const first_nl = std.mem.findScalar(u8, on, '\n') orelse return error.MissingPreferenceLine;

    try testing.expect(std.mem.startsWith(
        u8,
        on,
        PREFERENCE_HEAD ++ DIRECT_CLAUSE ++ PREFERENCE_TAIL ++ "\n",
    ));
    try testing.expect(std.mem.find(u8, off, PREFERENCE_HEAD) == null);
    try testing.expect(std.mem.find(u8, off, DIRECT_CLAUSE) == null);
    try testing.expect(std.mem.find(u8, off, PREFERENCE_TAIL) == null);
    try testing.expectEqualStrings(on[first_nl + 1 ..], off);
}

test "codemode description: tools-only and tooling flags toggle their clauses" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const tools_only_lsp = try build(arena, .{
        .form = .oracle,
        .tools_only = true,
        .lsp = true,
    });
    try testing.expect(std.mem.startsWith(
        u8,
        tools_only_lsp,
        PREFERENCE_HEAD ++ PREFERENCE_TAIL ++ "\n",
    ));
    try testing.expect(std.mem.find(u8, tools_only_lsp, DIRECT_CLAUSE) == null);
    try testing.expect(std.mem.find(u8, tools_only_lsp, LSP_LINE) != null);
    try testing.expect(std.mem.find(u8, tools_only_lsp, TS_LINE) == null);

    const ts_only = try build(arena, .{ .form = .oracle, .tree_sitter = true });
    try testing.expect(std.mem.find(u8, ts_only, DIRECT_CLAUSE) != null);
    try testing.expect(std.mem.find(u8, ts_only, LSP_LINE) == null);
    try testing.expect(std.mem.find(u8, ts_only, TS_LINE) != null);

    const neither = try build(arena, .{ .form = .oracle });
    try testing.expect(std.mem.find(u8, neither, LSP_LINE) == null);
    try testing.expect(std.mem.find(u8, neither, TS_LINE) == null);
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

test "codemode description: outcome pieces toggle revert, template, and guide precedence" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const base = try build(arena, .{ .form = .main, .outcome = .empty });
    try testing.expect(std.mem.find(u8, base, EXPECT) == null);
    try testing.expect(std.mem.find(u8, base, REVERT) == null);
    try testing.expect(std.mem.find(u8, base, TPL) == null);

    // Non-description outcome pieces leave the description unchanged.
    const unchanged = try build(arena, .{
        .form = .main,
        .outcome = .init(.{
            .ctx = true,
            .pass = true,
            .dedupe = true,
            .@"resume" = true,
        }),
    });
    try testing.expectEqualStrings(base, unchanged);

    // Composite turns on REVERT for editable forms, and leaves read-only forms without it.
    const comp = try build(arena, .{ .form = .main, .outcome = .initOne(.composite) });
    try testing.expect(std.mem.find(u8, comp, REVERT) != null);
    const comp_ro = try build(arena, .{
        .form = .subagent,
        .can_edit = false,
        .outcome = .initOne(.composite),
    });
    try testing.expect(std.mem.find(u8, comp_ro, REVERT) == null);
    const all = try build(arena, .{
        .form = .subagent,
        .report = true,
        .outcome = .initMany(&.{ .order, .expect, .revert, .tpl }),
    });
    const expect_pos = std.mem.find(u8, all, EXPECT) orelse return error.TestExpectedSubstring;
    const revert_pos = std.mem.find(u8, all, REVERT) orelse return error.TestExpectedSubstring;
    const tpl_pos = std.mem.find(u8, all, TPL) orelse return error.TestExpectedSubstring;
    try testing.expect(expect_pos < revert_pos and revert_pos < tpl_pos);

    // With guide on, the guide provides the template after an edit instead of TPL.
    const with_guide = try build(arena, .{
        .form = .subagent,
        .report = true,
        .outcome = .initMany(&.{ .order, .expect, .revert, .tpl, .guide }),
    });
    try testing.expect(std.mem.find(u8, with_guide, EXPECT) != null);
    try testing.expect(std.mem.find(u8, with_guide, REVERT) != null);
    try testing.expect(std.mem.find(u8, with_guide, TPL) == null);
    const last_nl = std.mem.findScalarLast(u8, all, '\n') orelse return error.TestExpectedSubstring;
    try testing.expectEqualStrings(all[0..last_nl], with_guide);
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

test "codemode description: DELEGATE names workflow.start{name=" {
    try testing.expect(std.mem.find(u8, DELEGATE, "workflow.start{name=") != null);
}

test "codemode description: inline interpreter clause, accept field, and catalog gating" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const main = try build(arena, .{ .form = .main });
    try testing.expect(
        std.mem.find(
            u8,
            main,
            "MUST: use Lua 5.4 + codemode for text, JSON, and data work -- never run inline " ++
                "python, node, ruby, perl, or any other non-Lua interpreter in run{}, blocked",
        ) != null,
    );
    try testing.expect(std.mem.find(u8, main, DELEGATE) != null);
    try testing.expect(std.mem.find(u8, main, "subagent.code") != null);

    const ps = try build(arena, .{ .form = .main, .powershell = true });
    try testing.expect(
        std.mem.find(
            u8,
            ps,
            "MUST: use Lua 5.4 + codemode for text, JSON, and data work -- never run inline " ++
                "python, node, ruby, perl, or any other non-Lua interpreter in run{}, blocked",
        ) != null,
    );
    // Subagents, oracles, and main runs without subagent in catalog omit delegation docs.
    for ([_]Options{
        .{ .form = .subagent },
        .{ .form = .subagent, .report = true },
        .{ .form = .oracle },
        .{ .form = .main, .subagent_available = false, .commitment_available = false },
    }) |opts| {
        const text = try build(arena, opts);
        try testing.expect(std.mem.find(u8, text, DELEGATE) == null);
        try testing.expect(std.mem.find(u8, text, "subagent.code") == null);
        try testing.expect(std.mem.find(u8, text, "subagent.list") == null);
        try testing.expect(std.mem.find(u8, text, "workflow.start") == null);
        try testing.expect(std.mem.find(u8, text, "commitment") == null);
        if (opts.report) {
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "done{"));
        } else {
            try testing.expect(std.mem.find(u8, text, "done{") == null);
        }
        try testing.expect(std.ascii.findIgnoreCase(text, "subagent") == null);
    }
}

test "codemode description: Combos read example shows several files and ranges in one call" {
    try testing.expect(std.mem.find(
        u8,
        HEAD_SEARCH,
        "Read files & ranges: text(read{path=\"src/a.c\"}); " ++
            "text(read{paths={\"src/a.c\",\"src/b.c\"}}); huge (>800 lines): " ++
            "text(read{path=\"src/b.c\",lines={{10,40},{90,120}}})",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_FAILURES,
        "edit{path, lines={a,b}, replace=...} | edit{path, line=N, before|after=...}",
    ) != null);
    try testing.expect(std.mem.find(u8, HEAD_FAILURES, "edit{path, old") == null);
    try testing.expect(std.mem.find(u8, HEAD_FAILURES, "full?") == null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_FAILURES,
        "read{path} returns the whole file up to 800 lines; " ++
            "read{paths={...}|paths=r.qid} 400 lines per file; " ++
            "use lines={a,b}|{{a,b},{c,d}} only past that",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_SEARCH,
        "edit{path=p,lines={a,b},replace=\"...\"}",
    ) != null);
    try testing.expect(std.mem.find(u8, HEAD_SEARCH, "old=...,new=...") == null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_SEARCH,
        "edit{path=p,edits={{lines={10,30},replace=\"...\"},{line=50,after=\"...\"}}}",
    ) != null);
}

test "codemode description: strict role and capability segmentation (decision 391)" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // main: never done{}, never msg{to?=parent}, never workflow.run; has workflow.start & deliver.
    const main_text = try build(arena, .{ .form = .main });
    try testing.expect(std.mem.find(u8, main_text, "done{") == null);
    try testing.expect(std.mem.find(u8, main_text, "msg{to?=parent}") == null);
    try testing.expect(std.mem.find(u8, main_text, "workflow.run") == null);
    try testing.expect(std.mem.find(u8, main_text, "workflow.start") != null);
    try testing.expect(std.mem.find(u8, main_text, "deliver{status=\"pass\"") != null);
    try testing.expect(std.mem.find(u8, main_text, "full?") == null);

    // orchestrator: workflow.run, msg{to?=parent}, done{} once; omits workflow.start/deliver.
    const orch_text = try build(arena, .{ .form = .orchestrator });
    try testing.expect(std.mem.find(u8, orch_text, "workflow.run") != null);
    try testing.expect(std.mem.find(u8, orch_text, "msg{to?=parent") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, orch_text, "done{"));
    try testing.expect(std.mem.find(u8, orch_text, "workflow.start") == null);
    try testing.expect(std.mem.find(u8, orch_text, "deliver{") == null);

    // subagent with report=true: mentions done{ exactly once (no duplicate REPORT_HELPER).
    const sub_text = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, sub_text, "done{"));
    try testing.expect(std.mem.find(u8, sub_text, REPORT_HELPER) != null);
    try testing.expect(std.mem.find(u8, sub_text, "deliver{") == null);

    // subagent with can_edit=false: omits edit{}, write{}, claim{}, and Refactor:.
    const ro_sub = try build(arena, .{ .form = .subagent, .report = true, .can_edit = false });
    try testing.expect(std.mem.find(u8, ro_sub, "edit{") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "write{") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "claim{") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "Refactor:") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "Explore+edit+check:") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ro_sub, "done{"));

    // oracle: implies read-only; omits done{}, edit{}, write{}, claim{}, and Refactor:.
    const oracle_text = try build(arena, .{ .form = .oracle });
    try testing.expect(std.mem.find(u8, oracle_text, "done{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "edit{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "write{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "claim{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "Refactor:") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "Explore+edit+check:") == null);
    // Query filter ops, dirs->files pipe, grep total, and native facts helpers are documented.
    try testing.expect(std.mem.find(
        u8,
        main_text,
        "where={col=val|{ne|contains|icontains|like|",
    ) != null);
    try testing.expect(std.mem.find(u8, main_text, "kind=\"dir\"") != null);
    try testing.expect(std.mem.find(u8, main_text, "-> {rows,paths,qid,total,text}") != null);
    try testing.expect(std.mem.find(u8, main_text, "stat{path=") != null);
    try testing.expect(std.mem.find(u8, main_text, "disk_free{path?}") != null);
    try testing.expect(std.mem.find(u8, main_text, "text(a, b, ...) and print(a, b, ...)") != null);
    try testing.expect(std.mem.find(u8, ro_sub, "remove{") == null);
    try testing.expect(
        std.mem.find(u8, main_text, "remove{caches?={\".zig-cache\",\"zig-out\"}, dir?}") != null,
    );
}

test "codemode description: deliver{} line shows inline stage form in main TAIL only" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const want = "inline=true stages MUST end with deliver{status=\"pass\", summary=\"...\"} " ++
        "(verb optional when 1 stage is open; host fills checks, git, not_checked; " ++
        "signature(\"workflow\")).";
    try testing.expect(std.mem.find(u8, TAIL, want) != null);
    try testing.expect(std.mem.find(u8, SUBAGENT_TAIL, want) == null);
    try testing.expect(std.mem.find(u8, ORCHESTRATOR_TAIL, want) == null);

    const main_text = try build(arena, .{ .form = .main });
    const sub_text = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.find(u8, main_text, want) != null);
    try testing.expect(std.mem.find(u8, sub_text, want) == null);
}

test "codemode description: marker budget and zero frequency markers on check/tests" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const cases = [_]Options{
        .{ .form = .main },
        .{ .form = .main, .subagent_available = false },
        .{ .form = .orchestrator },
        .{ .form = .orchestrator, .subagent_available = false },
        .{ .form = .subagent, .report = true },
        .{ .form = .subagent, .report = false },
        .{ .form = .subagent, .report = true, .can_edit = false },
        .{ .form = .oracle },
    };
    for (cases) |opts| {
        const desc = try build(arena, opts);
        try testing.expect(std.mem.count(u8, desc, "MUST") <= 5);
        var it = std.mem.splitScalar(u8, desc, '\n');
        while (it.next()) |line| {
            const has_marker = std.mem.find(u8, line, "MUST") != null or
                std.mem.find(u8, line, "CRITICAL") != null;
            if (has_marker) {
                try testing.expect(std.mem.find(u8, line, "tests{") == null);
            }
        }
    }
}

test "codemode description: lean shrinks rendered bytes by 45-52% while keeping safety rules" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const ref_main = try build(arena, .{ .form = .main, .variant = .reference });
    const lean_main = try build(arena, .{ .form = .main, .variant = .lean });
    const saved_pct = ((ref_main.len - lean_main.len) * 100) / ref_main.len;
    errdefer std.debug.print(
        "lean main savings: ref={d} lean={d} saved={d}%\n",
        .{ ref_main.len, lean_main.len, saved_pct },
    );
    try testing.expect(saved_pct >= 45 and saved_pct <= 52);

    // High-ROI safety & behavioral rules stay intact.
    for ([_][]const u8{
        "read{paths={...}}",
        "edit{path, lines={a,b}, replace=...}",
        "edits={{lines={a,b}, replace=...}, ...}",
        "bottom-up",
        "seen=\"lint\"|true",
        "only lines before earlier edits keep original numbers",
        "git{rev?, base?, range?, staged?, hunks?, paths?, log?, show?}",
        "git.<verb>{dir?, ...} (status, diff, log, show, add, commit, push, pull, fetch",
        "MUST: use codemode built-ins and Lua 5.4 instead of shelling out in run{}",
        "not git/gh in run{}",
        "Ymir: sessions, runs, events, messages, mail, plans, steps, backlog, decisions (of=)",
        "db{name=\"session\"|\"project\"|\"ymir\", schema=true|sql=...}",
        "prefer query{} for Ymir state",
        "wait=N",
        "Lua: .. joins numbers/booleans directly",
        "fmt(\"%s %d %v\", ...)",
        "never replay writes that already ran",
        "resume{run=\"rN\", ...}",
        "continue{run=\"rN\"}",
        "a silent script echoes the last call",
        "read{path, symbol=\"name\"|symbols={...}}",
        "local ok, report, items = check{paths?={...}} returns 3 values",
        "emit report, not only ok",
        "query={{clone=r.qid}}",
        "workflow.start{",
        "deliver{status=\"pass\", summary=\"...\"}",
        "help(\"query\")",
        "signature(\"git\"|\"pr\"|\"issue\")",
        "help(\"expect\")",
        "help(\"revert\")",
    }) |must_keep| {
        try testing.expect(std.mem.find(u8, lean_main, must_keep) != null);
    }

    // Cold verb lists & duplicate sections are omitted under lean.
    for ([_][]const u8{
        "git.status|diff|log|show",
        "Helpers (\"-> a, b\"",
        "Shell to codemode (",
    }) |cut_text| {
        try testing.expect(std.mem.find(u8, lean_main, cut_text) == null);
    }

    // All forms stay within marker budget and significantly smaller than reference.
    const forms = [_]Options{
        .{ .form = .main, .variant = .lean },
        .{ .form = .orchestrator, .variant = .lean },
        .{ .form = .subagent, .report = true, .variant = .lean },
        .{ .form = .subagent, .report = false, .variant = .lean },
        .{ .form = .oracle, .variant = .lean },
    };
    for (forms) |opts| {
        var ref_opts = opts;
        ref_opts.variant = .reference;
        const ref_desc = try build(arena, ref_opts);
        const lean_desc = try build(arena, opts);
        try testing.expect(lean_desc.len < ref_desc.len);
        try testing.expect(std.mem.count(u8, lean_desc, "MUST") <= 5);
        var it = std.mem.splitScalar(u8, lean_desc, '\n');
        while (it.next()) |line| {
            const has_marker = std.mem.find(u8, line, "MUST") != null or
                std.mem.find(u8, line, "CRITICAL") != null;
            if (has_marker) {
                try testing.expect(std.mem.find(u8, line, "tests{") == null);
            }
        }
    }
}

test "codemode description: direct meets strict byte caps and omits cold tools upfront" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lean_main = try build(arena, .{ .form = .main, .variant = .lean });
    const direct_main = try build(arena, .{
        .form = .main,
        .variant = .direct,
        .lsp = true,
        .tree_sitter = true,
    });
    const direct_sub = try build(arena, .{
        .form = .subagent,
        .report = true,
        .variant = .direct,
        .lsp = true,
        .tree_sitter = true,
    });
    const direct_orch = try build(arena, .{ .form = .orchestrator, .variant = .direct });
    const direct_oracle = try build(arena, .{ .form = .oracle, .variant = .direct });

    try testing.expect(direct_sub.len <= 2400);
    try testing.expect(direct_main.len <= 2800);
    try testing.expect(direct_orch.len <= 2800);
    try testing.expect(direct_oracle.len <= 2400);
    try testing.expect(((lean_main.len - direct_main.len) * 100) / lean_main.len >= 60);

    for ([_][]const u8{ direct_main, direct_sub, direct_orch, direct_oracle }) |desc| {
        try testing.expect(std.mem.find(u8, desc, "lsp{") == null);
        try testing.expect(std.mem.find(u8, desc, "pr{") == null);
        try testing.expect(std.mem.find(u8, desc, "issue{") == null);
        try testing.expect(std.mem.find(u8, desc, "tests{") == null);
        try testing.expect(std.mem.find(u8, desc, "help(\"topic\")") != null);
        try testing.expect(std.mem.find(u8, desc, "signature(\"name\")") != null);
        try testing.expect(std.mem.find(u8, desc, "MUST") == null);
        try testing.expect(std.mem.find(u8, desc, "CRITICAL") == null);
    }
}
