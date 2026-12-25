//! The codemode tool description that the model reads: the four agent forms (main, orchestrator,
//! subagent, oracle), built from fixed pieces in one order (docs 03b section 1).
//!
//! The order of the goals of these texts is correctness, then speed, then tokens (user decision
//! 2026-12-17): the text is dense, but each argument, default, result shape and guardrail stays;
//! no contract is dropped to save bytes, and each rule is in 1 block.
const std = @import("std");
const Allocator = std.mem.Allocator;
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const prompts = @import("../prompts/codemode.zig");
const texts = @import("../prompts/texts.zig");
const policy_layers = @import("../policy/layers.zig");

/// The intro that starts every codemode description.
pub const INTRO = prompts.DIRECT_INTRO;
pub const Capability = policy_layers.Capability;
pub const CapabilitySet = policy_layers.CapabilitySet;
pub const DoneProfile = prompts.DoneProfile;
pub const BASH_PREFERENCE = prompts.BASH_PREFERENCE;
pub const TS_LINE = prompts.TS_LINE;
pub const DESC_HEAD = prompts.DESC_HEAD;
pub const PROJECT_HEAD = prompts.PROJECT_HEAD;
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
    /// The setting `codemode_preferred`; absent means on.
    preferred: bool = true,
    /// Codemode is the only tool sent (the tools mode `codemode`).
    tools_only: bool = false,
    powershell: bool = false,
    /// The project's shell-to-codemode lines, in their order.
    project_lines: []const []const u8 = &.{},
    /// A tree-sitter grammar covers a project file type.
    tree_sitter: bool = false,
    /// The run must file a report: the subagent form gets its done{} guidance. The orchestrator
    /// form names done{} always, and main and oracle file no report: they ignore this.
    report: bool = false,
    /// Selects tailored `done{}` examples for agents that file a report (ignored when no `done{}`).
    done_profile: DoneProfile = .generic,
    /// The outcome pieces on (`YMIR_OUTCOME`) select the order clause and outcome lines.
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
    /// Whether the active tool catalog exposes `subagent` delegation. Null follows `form.plans()`.
    subagent_available: ?bool = null,
    /// Whether the active tool catalog exposes `commitment`. Null follows `form.plans()`.
    commitment_available: ?bool = null,
    /// Whether the role/catalog can edit or write files. `form == .oracle` implies read-only.
    can_edit: bool = true,
    /// Project has at least one available `check{}` checker (configured or language-detected on PATH).
    has_check: bool = false,
    /// Project has an available `tests{}` runner (configured or language-detected on PATH).
    has_tests: bool = false,
    /// Capabilities disabled by active access policy / sandbox network posture.
    /// Empty (the default) produces byte-for-byte identical output with zero cache impact.
    disabled_caps: CapabilitySet = CapabilitySet.empty,

    pub fn can_delegate(options: Options) bool {
        if (options.disabled_caps.contains(.subagent)) return false;
        return options.subagent_available orelse options.form.plans();
    }

    pub fn allows_edit(options: Options) bool {
        if (options.disabled_caps.contains(.write)) return false;
        return options.can_edit and options.form != .oracle;
    }
};

/// The text of this session for `key`.
fn piece(key: texts.Key(.codemode)) []const u8 {
    return texts.get(.codemode, key);
}

/// The codemode description, in `arena`. The order of the pieces: the intro, the recipes and core
/// tools for the role's capabilities, the discovery line, the role tail, and the project lines.
pub fn build(arena: Allocator, options: Options) Allocator.Error![]const u8 {
    const editable = options.allows_edit();
    const emit_check = options.has_check and !options.disabled_caps.contains(.shell);
    const emit_tests = options.has_tests and !options.disabled_caps.contains(.shell);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, piece(.intro));
    try out.appendSlice(arena, piece(.query));
    try out.appendSlice(arena, piece(if (editable) .patterns_edit else .patterns_read));
    if (editable and (emit_check or emit_tests)) {
        const verify_recipe = if (emit_check and emit_tests)
            piece(.verify_both)
        else if (emit_check)
            piece(.verify_check)
        else
            piece(.verify_tests);
        try out.appendSlice(arena, verify_recipe);
    }
    const core = if (editable) piece(.core_edit) else piece(.core_read);
    if (emit_check or emit_tests) {
        if (std.mem.find(u8, core, RUN_LINE)) |pos| {
            try out.appendSlice(arena, core[0..pos]);
            if (emit_check) try out.appendSlice(arena, piece(.check_line));
            if (emit_tests) try out.appendSlice(arena, piece(.tests_line));
            try out.appendSlice(arena, core[pos..]);
        } else {
            try out.appendSlice(arena, core);
        }
    } else {
        try out.appendSlice(arena, core);
    }
    try out.appendSlice(arena, piece(.on_demand));
    switch (options.form) {
        .main => {
            if (options.can_delegate()) {
                try out.appendSlice(arena, piece(.main));
            } else {
                try out.appendSlice(arena, piece(.main_restricted));
            }
        },
        .orchestrator => {
            if (options.can_delegate()) {
                try out.appendSlice(arena, piece(.orchestrator));
            } else {
                try out.appendSlice(arena, piece(.subagent));
                try out.append(arena, '\n');
                try out.appendSlice(arena, prompts.done_guidance(.orchestrator));
            }
        },
        .subagent => {
            if (options.report) {
                if (options.done_profile == .generic) {
                    try out.appendSlice(arena, piece(.subagent_report));
                } else {
                    try out.appendSlice(arena, piece(.subagent));
                    try out.append(arena, '\n');
                    try out.appendSlice(arena, prompts.done_guidance(options.done_profile));
                }
            } else {
                try out.appendSlice(arena, piece(.subagent));
            }
        },
        .oracle => try out.appendSlice(arena, piece(.oracle)),
    }
    if (options.project_lines.len > 0) {
        try out.appendSlice(arena, piece(.project_head));
        for (options.project_lines) |line| try out.print(arena, "\n  {s}", .{line});
    }
    if (options.disabled_caps.count() == 0) return out.items;
    return project_disabled_direct(arena, out.items, options.disabled_caps);
}
fn replace_all(
    arena: Allocator,
    text: []const u8,
    needle: []const u8,
    replacement: []const u8,
) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, needle) == null) return text;
    return std.mem.replaceOwned(u8, arena, text, needle, replacement);
}

/// Removes full lines starting with `prefix` (including their leading `\n`).
fn remove_prefixed_line(
    arena: Allocator,
    text: []const u8,
    prefix: []const u8,
) Allocator.Error![]const u8 {
    var cur = text;
    while (std.mem.find(u8, cur, prefix)) |start| {
        const line_end = std.mem.findScalarPos(u8, cur, start + 1, '\n') orelse cur.len;
        const head = cur[0..start];
        const tail = cur[line_end..];
        cur = try std.mem.concat(arena, u8, &.{ head, tail });
    }
    return cur;
}

/// One cut of the capability projection: the text that leaves the rendered description while a
/// capability is off.
const Cut = struct {
    op: Op,
    needle: []const u8,
    /// What a `replace` cut puts in the place of the needle.
    with: []const u8 = "",
    /// The prompt pieces that hold the needle. `checked_cuts` refuses a needle that one of them
    /// does not hold, so a prompt edit cannot leave a cut that matches nothing.
    sources: []const []const u8,

    const Op = enum {
        /// Each occurrence of the needle becomes `with`.
        replace,
        /// Each line that starts with the needle goes, with the `\n` that starts the needle.
        drop_line,
    };
};

const CORE_PIECES = [_][]const u8{ prompts.DIRECT_CORE_EDIT, prompts.DIRECT_CORE_RO };

/// `list`, after the compiler found each needle in each of its sources.
fn checked_cuts(comptime list: []const Cut) []const Cut {
    comptime {
        @setEvalBranchQuota(2_000_000);
        for (list) |cut| {
            if (cut.needle.len == 0) @compileError("a projection cut has an empty needle");
            if (cut.sources.len == 0) @compileError(
                "the projection needle has no source: " ++ cut.needle,
            );
            if (cut.op == .drop_line and cut.needle[0] != '\n') @compileError(
                "a drop_line needle starts with a line feed: " ++ cut.needle,
            );
            for (cut.sources) |source| {
                if (std.mem.find(u8, source, cut.needle) == null) @compileError(
                    "the projection needle is not in its prompt piece: " ++ cut.needle,
                );
            }
        }
        return list;
    }
}

const SHELL_CUTS = checked_cuts(&.{
    .{ .op = .drop_line, .needle = "\n- run{cmd=", .sources = &CORE_PIECES },
    .{
        .op = .replace,
        .needle = "|procs",
        .sources = &.{prompts.DIRECT_QUERY},
    },
});
// DIRECT_INTRO is capability-agnostic; allows_edit() selects RO patterns/core when .write is off.
const WRITE_CUTS = checked_cuts(&.{});
const HTTP_CUTS = checked_cuts(&.{
    .{ .op = .replace, .needle = " | help{load=\"http\"}", .sources = &.{prompts.DIRECT_JIT} },
    .{ .op = .replace, .needle = "|http", .sources = &.{prompts.DIRECT_JIT} },
});
const GIT_CUTS = checked_cuts(&.{
    .{ .op = .drop_line, .needle = "\n- git{", .sources = &CORE_PIECES },
    .{
        .op = .replace,
        .needle = ", diff = git{staged=true, hunks=true}",
        .sources = &.{prompts.DIRECT_PATTERNS_RO},
    },
    .{ .op = .replace, .needle = "git|", .sources = &.{prompts.DIRECT_JIT} },
});
const SUBAGENT_CUTS = checked_cuts(&.{
    .{ .op = .replace, .needle = "|workflow", .sources = &.{prompts.DIRECT_JIT} },
});
/// The cuts of one capability. The switch has no `else`: a new capability does not compile
/// before its cuts are decided.
fn cuts(cap: Capability) []const Cut {
    return switch (cap) {
        .shell => SHELL_CUTS,
        .write => WRITE_CUTS,
        .http => HTTP_CUTS,
        .git => GIT_CUTS,
        .subagent => SUBAGENT_CUTS,
        // No direct piece names an MCP call.
        .mcp => &.{},
    };
}

/// The call tokens of one capability: a description built with the capability off holds none
/// of them as the start of a name (`workflow.run{` is no `run{`). The switch has no `else`.
pub fn call_tokens(cap: Capability) []const []const u8 {
    return switch (cap) {
        .shell => &.{ "run{", "procs{" },
        .write => &.{ "edit{", "write{", "mv{", "cp{", "mkdir{", "rm{" },
        .http => &.{ "http{", "\"http\"" },
        .git => &.{ "git.", "git{" },
        .subagent => &.{ "subagent.", "workflow." },
        .mcp => &.{"mcp."},
    };
}

/// True when `text` holds `token` as the start of a name: not after a letter, a digit, `_` or
/// `.`.
pub fn has_call_token(text: []const u8, token: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, token)) |at| {
        if (at == 0) return true;
        const before = text[at - 1];
        if (!std.ascii.isAlphanumeric(before) and before != '_' and before != '.') return true;
        pos = at + 1;
    }
    return false;
}

fn project_disabled_direct(
    arena: Allocator,
    rendered: []const u8,
    disabled_caps: CapabilitySet,
) Allocator.Error![]const u8 {
    var out = rendered;
    for (std.enums.values(Capability)) |cap| {
        if (!disabled_caps.contains(cap)) continue;
        for (cuts(cap)) |cut| {
            out = switch (cut.op) {
                .replace => try replace_all(arena, out, cut.needle, cut.with),
                .drop_line => try remove_prefixed_line(arena, out, cut.needle),
            };
        }
    }
    return out;
}

const RUN_LINE = "- run{cmd=";

/// Why `text` cannot take the place of the embedded text `id`; null: it can. The build puts the
/// check lines before the run line, and the projection of a disabled capability cuts by needle:
/// a text without the needles would lose lines or name a call that the role does not have.
pub fn override_fault(
    arena: Allocator,
    id: texts.Id,
    text: []const u8,
) Allocator.Error!?[]const u8 {
    if (id.file() != .codemode) return null;
    if (id == texts.id_of(.codemode, .run_line) and !std.mem.startsWith(u8, text, RUN_LINE)) {
        return "the text must start with \"" ++ RUN_LINE ++ "\"";
    }
    for (std.enums.values(Capability)) |cap| {
        const before = try project_disabled_direct(arena, texts.raw(id), .initOne(cap));
        const after = try project_disabled_direct(arena, text, .initOne(cap));
        for (call_tokens(cap)) |token| {
            if (has_call_token(before, token) or !has_call_token(after, token)) continue;
            return try arena.print(
                "\"{s}\" stays in the text when the capability {t} is off; keep the form of the " ++
                    "embedded text",
                .{ token, cap },
            );
        }
    }
    return null;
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

/// The fixed project of the form tests: two project lines, a tree-sitter grammar.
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
    try testing.expect(std.mem.find(u8, main, prompts.DIRECT_DELEGATE_MAIN) != null);
    try testing.expect(std.mem.find(u8, main, "workflow.start") != null);
    try testing.expect(std.mem.find(u8, main, "done{") == null);
    try testing.expect(std.mem.find(u8, main, PROJECT_HEAD) != null);
    for (PROJECT_LINES) |line| try testing.expect(std.mem.find(u8, main, line) != null);
    try testing.expect(std.mem.find(u8, orch, prompts.DIRECT_DELEGATE_ORCHESTRATOR) != null);
    try testing.expect(std.mem.count(u8, orch, "done{") >= 2);

    const subagent_report = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.find(u8, subagent_report, prompts.DIRECT_DELEGATE_MAIN) == null);
    try testing.expect(std.mem.endsWith(u8, subagent_report, prompts.DIRECT_SUBAGENT_REPORT));
    try testing.expect(std.mem.find(u8, subagent_report, PROJECT_HEAD) == null);

    const subagent_plain = try build(arena, .{ .form = .subagent });
    const oracle = try build(arena, .{ .form = .oracle });
    try testing.expect(!std.mem.eql(u8, subagent_plain, oracle));
    try testing.expect(std.mem.find(u8, oracle, "subagent.code") == null);
    try testing.expect(std.mem.find(u8, oracle, "done{") == null);
}

test "codemode description: report changes the subagent form only" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // A plan step's run expects a report in any role: an orchestrator's form names done{} itself.
    for ([_]Form{ .main, .orchestrator, .oracle }) |form| {
        const plain = try build(arena, .{ .form = form });
        const reported = try build(arena, .{ .form = form, .report = true });
        try testing.expectEqualStrings(plain, reported);
    }
    const subagent_plain = try build(arena, .{ .form = .subagent });
    const subagent_report = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(!std.mem.eql(u8, subagent_plain, subagent_report));
}

test "codemode description: the settings and outcome pieces leave the text unchanged" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const base = try build(arena, .{ .form = .main });
    for ([_]Options{
        .{ .form = .main, .preferred = false },
        .{ .form = .main, .tools_only = true },
        .{ .form = .main, .powershell = true },
        .{ .form = .main, .tree_sitter = true },
        .{ .form = .main, .outcome = .empty },
        .{ .form = .main, .outcome = .initMany(&.{ .order, .expect, .tpl, .guide }) },
    }) |options| try testing.expectEqualStrings(base, try build(arena, options));
    try testing.expect(std.mem.startsWith(u8, base, INTRO));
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

test "codemode description: catalog gating of delegation and done{}" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const main = try build(arena, .{ .form = .main });
    try testing.expect(std.mem.find(u8, main, prompts.DIRECT_DELEGATE_MAIN) != null);
    try testing.expect(std.mem.find(u8, main, "workflow.catalog") != null);

    // Subagents, oracles, and main runs without subagent in catalog omit delegation docs.
    for ([_]Options{
        .{ .form = .subagent },
        .{ .form = .subagent, .report = true },
        .{ .form = .oracle },
        .{ .form = .main, .subagent_available = false, .commitment_available = false },
    }) |opts| {
        const text = try build(arena, opts);
        try testing.expect(std.mem.find(u8, text, prompts.DIRECT_DELEGATE_MAIN) == null);
        try testing.expect(std.mem.find(u8, text, "subagent.code") == null);
        try testing.expect(std.mem.find(u8, text, "subagent.list") == null);
        try testing.expect(std.mem.find(u8, text, "workflow.start") == null);
        try testing.expect(std.mem.find(u8, text, "commitment") == null);
        if (opts.report) {
            try testing.expect(std.mem.count(u8, text, "done{") >= 2);
        } else {
            try testing.expect(std.mem.find(u8, text, "done{") == null);
        }
        try testing.expect(std.ascii.findIgnoreCase(text, "subagent") == null);
    }
}

test "codemode description: strict role and capability segmentation (decision 391)" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // main: never done{}, never msg{to?=parent}, never workflow.run; has workflow.start.
    const main_text = try build(arena, .{ .form = .main });
    try testing.expect(std.mem.find(u8, main_text, "done{") == null);
    try testing.expect(std.mem.find(u8, main_text, "msg{to?=parent}") == null);
    try testing.expect(std.mem.find(u8, main_text, "workflow.run") == null);
    try testing.expect(std.mem.find(u8, main_text, "workflow.start") != null);
    try testing.expect(std.mem.find(u8, main_text, "workflow.catalog{") != null);
    try testing.expect(std.mem.find(u8, main_text, "subagent.code") == null);
    try testing.expect(std.mem.find(u8, main_text, "deliver{") == null);
    try testing.expect(std.mem.find(u8, main_text, "#ref:Collection") != null);

    // orchestrator: workflow.run, msg{to?=parent}, wait_forms, done{} examples; no start/deliver.
    const orch_text = try build(arena, .{ .form = .orchestrator });
    try testing.expect(std.mem.find(u8, orch_text, "workflow.run") != null);
    try testing.expect(std.mem.find(u8, orch_text, "msg{to?=parent") != null);
    try testing.expect(std.mem.find(u8, orch_text, "NEVER poll") != null);
    try testing.expect(std.mem.count(u8, orch_text, "done{") >= 2);
    try testing.expect(std.mem.find(u8, orch_text, "workflow.start") == null);
    try testing.expect(std.mem.find(u8, orch_text, "deliver{") == null);
    // subagent with report=true: includes done{} examples; omits deliver{}.
    const sub_text = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.count(u8, sub_text, "done{") >= 2);
    try testing.expect(std.mem.find(u8, sub_text, "deliver{") == null);

    // subagent with can_edit=false: omits edit{}, write{}, claim{}, and Refactor:.
    const ro_sub = try build(arena, .{ .form = .subagent, .report = true, .can_edit = false });
    try testing.expect(std.mem.find(u8, ro_sub, "edit{") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "write{") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "claim{") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "Refactor:") == null);
    try testing.expect(std.mem.find(u8, ro_sub, "Explore+edit+check:") == null);
    try testing.expect(std.mem.count(u8, ro_sub, "done{") >= 2);

    // oracle: implies read-only; omits done{}, edit{}, write{}, claim{}, and Refactor:.
    const oracle_text = try build(arena, .{ .form = .oracle });
    try testing.expect(std.mem.find(u8, oracle_text, "done{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "edit{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "write{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "claim{") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "Refactor:") == null);
    try testing.expect(std.mem.find(u8, oracle_text, "Explore+edit+check:") == null);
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

test "codemode description: direct omits cold tools upfront and keeps the run{} rules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const direct_main = try build(arena, .{
        .form = .main,
        .tree_sitter = true,
    });
    const direct_sub = try build(arena, .{
        .form = .subagent,
        .report = true,
        .tree_sitter = true,
    });
    const direct_orch = try build(arena, .{ .form = .orchestrator });
    const direct_oracle = try build(arena, .{ .form = .oracle });

    for ([_][]const u8{ direct_main, direct_sub, direct_orch, direct_oracle }) |desc| {
        try testing.expect(std.mem.find(u8, desc, "pr{") == null);
        try testing.expect(std.mem.find(u8, desc, "issue{") == null);
        const git_line = "- git{\"status\",\"-s\"} | git{args={...}, dir?, expect?}";
        try testing.expect(std.mem.find(u8, desc, git_line) != null);
        try testing.expect(std.mem.find(u8, desc, "- run{cmd=") != null);
        try testing.expect(std.mem.find(u8, desc, "check{") == null);
        try testing.expect(std.mem.find(u8, desc, "tests{") == null);
        try testing.expect(std.mem.find(u8, desc, "depth= adds dirs") != null);
        try testing.expect(std.mem.find(u8, desc, "#ref:where ops:") != null);
        try testing.expect(std.mem.find(u8, desc, "<=800L/48KiB") != null);
        try testing.expect(
            std.mem.find(u8, desc, "regex?=true") != null and
                std.mem.find(u8, desc, "regex=false literal") != null,
        );
        try testing.expect(std.mem.find(u8, desc, "expect?=\"ok\"|\"any\"") != null);
        try testing.expect(std.mem.find(u8, desc, ":select{\"a\", alias=\"col\"") != null);
        try testing.expect(std.mem.find(u8, desc, "Closed world:") != null);
        try testing.expect(std.mem.find(
            u8,
            desc,
            "`:` methods work on any list, string, tool result, or nil",
        ) != null);
        try testing.expect(std.mem.find(
            u8,
            desc,
            "path={\"a\",\"b\"} or r:read(opts?) -> " ++
                "{items={{path,content,text,total,first,last}},paths,text,more?}",
        ) != null);
        try testing.expect(std.mem.find(u8, desc, "skill{load=\"name\"}->str") != null);
        try testing.expect(std.mem.find(u8, desc, "wait{mail=true,seconds?=30}") != null);
        try testing.expect(std.mem.find(u8, desc, "stat{path}") != null);
        try testing.expect(std.mem.find(u8, desc, "sessions|plans|procs") != null);
        try testing.expect(std.mem.find(u8, desc, "disk_free{path?}") != null);
        try testing.expect(std.mem.find(u8, desc, "Help: help{db=\"session\"") != null);
        try testing.expect(std.mem.find(u8, desc, "schema=true") != null);
        try testing.expect(std.mem.find(u8, desc, "contract(\"name\")") != null);
        try testing.expect(std.mem.find(u8, desc, "NEVER try() run/git calls.") != null);
        try testing.expect(
            std.mem.find(u8, desc, "never ++/+, never tostring()") != null,
        );
        try testing.expect(std.mem.find(u8, desc, "text/rows/items/lines never nil") != null);
        try testing.expect(std.mem.find(u8, desc, "Collection (#ref:Collection") != null);
        try testing.expect(std.mem.find(u8, desc, "NO .stdout--use .text/.tail") != null);
        try testing.expect(std.mem.find(u8, desc, "<=800L/file") != null);
        try testing.expect(std.mem.find(u8, desc, "string ops on .stdout") != null);
        try testing.expect(std.mem.find(u8, desc, "- files{path?, glob?, depth?}") != null);
        try testing.expect(std.mem.find(u8, desc, "- symbols{kind?=\"defs\"|\"refs\"|\"callers\"") != null);
        try testing.expect(std.mem.find(u8, desc, "- db{target?=\"session\"|\"project\"") != null);
        try testing.expect(std.mem.find(u8, desc, "help(\"word\")") != null);
        try testing.expect(std.mem.find(u8, desc, "signature(\"name\")") != null);
        try testing.expect(std.mem.find(u8, desc, "[=x[...]=x]") != null);
        try testing.expect(std.mem.find(u8, desc, "Failed run/git halts next effect") != null);
        try testing.expect(std.mem.find(u8, desc, "expect?=\"ok\"|\"any\"|\"fail\"") != null);
        try testing.expect(std.mem.find(u8, desc, "help{load=\"regex\"}") != null);
        try testing.expect(std.mem.find(u8, desc, ":all(max_pages?=32)") != null);
    }
    for ([_][]const u8{ direct_sub, direct_oracle }) |desc| {
        try testing.expect(std.mem.find(u8, desc, "local m = wait{mail=true") != null);
        try testing.expect(std.mem.find(u8, desc, "->{woke,text,why?}") != null);
    }
    try testing.expect(std.mem.find(
        u8,
        direct_main,
        "plan{title,steps={\"...\"}} | " ++
            "plan{step=N,state=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\"}",
    ) != null);
    for ([_][]const u8{ direct_main, direct_sub, direct_orch }) |desc| {
        try testing.expect(std.mem.find(u8, desc, "help{load=\"git\"}") != null);
        try testing.expect(std.mem.find(u8, desc, "replace=[=e[...]=e]") != null);
    }
    try testing.expect(std.mem.find(u8, direct_main, "workflow.catalog{") != null);
    try testing.expect(std.mem.find(u8, direct_main, "NEVER poll") != null);
    try testing.expect(std.mem.find(u8, direct_main, "help{load=\"plan\"}") != null);
    try testing.expect(std.mem.find(u8, direct_main, "ask_user{questions=") != null);
    try testing.expect(std.mem.find(
        u8,
        direct_main,
        "workflow.start{name|path|code,args?,model?,effort?,models?,context?=",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        direct_main,
        "plan{action=\"list\"|\"show\"|\"drop\",id=N}",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        direct_main,
        "- NO->DO: for/ipairs->xs:where(p):map(f)",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        direct_main,
        "- Partial read fail w/ ok siblings:",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        direct_sub,
        "checks only from check/tests/steps, NOT run",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        direct_sub,
        "when verified via run, pass explicit checks={{cmd=\"...\", exit=0}}",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        direct_orch,
        "workflow.run{name|path|code,args?}->{run,text}",
    ) != null);
}
test "codemode description: capability projection preserves empty cache-hit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Empty CapabilitySet is byte-for-byte identical to default options across all forms.
    for ([_]Form{ .main, .orchestrator, .subagent, .oracle }) |form| {
        const base = try build(arena, .{ .form = form });
        const explicit_empty = try build(arena, .{
            .form = form,
            .disabled_caps = CapabilitySet.empty,
        });
        try testing.expectEqualStrings(base, explicit_empty);
    }

    // 2. Disabling .http removes http from the direct description and shrinks it.
    const base_main = try build(arena, .{ .form = .main });
    var no_http: CapabilitySet = .empty;
    no_http.insert(.http);
    const direct_no_http = try build(arena, .{
        .form = .main,
        .disabled_caps = no_http,
    });
    try testing.expect(direct_no_http.len < base_main.len);
    try testing.expect(std.mem.find(u8, direct_no_http, "http") == null);
    try testing.expect(std.mem.find(u8, direct_no_http, "help(\"word\")") != null);
    // 3. Disabling .shell, .write, .git, .subagent, .mcp omits each surface and shrinks further.
    var all_disabled: CapabilitySet = .empty;
    for (std.enums.values(Capability)) |cap| all_disabled.insert(cap);
    const direct_locked = try build(arena, .{
        .form = .main,
        .disabled_caps = all_disabled,
    });
    try testing.expect(direct_locked.len < direct_no_http.len);
    try testing.expect(std.mem.find(u8, direct_locked, "help{load=\"http\"}") == null);
    try testing.expect(std.mem.find(u8, direct_locked, "- run{") == null);
    try testing.expect(std.mem.find(u8, direct_locked, "procs{") == null);
    try testing.expect(std.mem.find(u8, direct_locked, "git{") == null);
    try testing.expect(std.mem.find(u8, direct_locked, "- edit{") == null);
    try testing.expect(std.mem.find(u8, direct_locked, "- write{") == null);
    try testing.expect(std.mem.find(u8, direct_locked, "subagent.") == null);
    try testing.expect(std.mem.find(u8, direct_locked, "workflow") == null);
    try testing.expect(std.mem.find(
        u8,
        direct_locked,
        "tail?<=2000",
    ) != null);
}

test "codemode description: tailored done{} examples go only to agents that use done{}" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Non-reporting roles never receive done{}, even if done_profile is set.
    for ([_]Options{
        .{ .form = .main, .done_profile = .{ .task = .review } },
        .{ .form = .oracle, .done_profile = .{ .task = .review } },
        .{ .form = .subagent, .report = false, .done_profile = .{ .task = .review } },
    }) |opts| {
        const text = try build(arena, opts);
        try testing.expect(std.mem.find(u8, text, "done{") == null);
    }

    // Every TaskKind profile for reporting subagents emits tailored, flat done{} examples.
    const kind_needles = [_]struct { kind: prompts.TaskKind, needle: []const u8 }{
        .{ .kind = .code, .needle = "checks={{cmd=\"...\", exit=0}}" },
        .{ .kind = .integrate, .needle = "checks={{cmd=\"...\", exit=0}}" },
        .{ .kind = .docs, .needle = "checks={{cmd=\"...\", exit=0}}" },
        .{ .kind = .fix, .needle = "red_green={\"<test name>\"}" },
        .{ .kind = .review, .needle = "verdict=\"approve\"" },
        .{ .kind = .investigate, .needle = "answer=\"full answer\"" },
        .{ .kind = .design, .needle = "doc_path=\"docs/x.md\"" },
        .{ .kind = .eval, .needle = "verdict=\"pass\"" },
        .{ .kind = .summarize, .needle = "done_since=" },
    };
    for (kind_needles) |c| {
        const text = try build(arena, .{
            .form = .subagent,
            .report = true,
            .done_profile = .{ .task = c.kind },
        });
        try testing.expect(std.mem.find(u8, text, "never result={...}") != null);
        try testing.expect(std.mem.find(u8, text, c.needle) != null);
        try testing.expect(std.ascii.findIgnoreCase(text, "subagent") == null);
        try testing.expect(std.mem.find(u8, text, "deliver{") == null);
    }

    // Reviewer profile explicitly includes both approve and changes + blockers examples.
    const rev = try build(arena, .{
        .form = .subagent,
        .report = true,
        .can_edit = false,
        .done_profile = .{ .task = .review },
    });
    try testing.expect(std.mem.find(u8, rev, "verdict=\"approve\"") != null);
    try testing.expect(std.mem.find(u8, rev, "verdict=\"changes\"") != null);
    try testing.expect(std.mem.find(u8, rev, "blockers={{path=") != null);
    try testing.expect(std.mem.find(u8, rev, "status=\"issues\"") != null);
    try testing.expect(std.mem.find(u8, rev, "signature(\"done\")") != null);
    try testing.expect(std.mem.find(u8, rev, "checks={{cmd=\"...\", exit=0}}") != null);
}

fn has_balanced_delimiters(text: []const u8) bool {
    var parens: i32 = 0;
    var braces: i32 = 0;
    for (text) |c| {
        switch (c) {
            '(' => parens += 1,
            ')' => {
                parens -= 1;
                if (parens < 0) return false;
            },
            '{' => braces += 1,
            '}' => {
                braces -= 1;
                if (braces < 0) return false;
            },
            else => {},
        }
    }
    return parens == 0 and braces == 0;
}

fn has_forbidden_lua_tostring(text: []const u8) bool {
    const needle = "to" ++ "string(";
    const never = "never ";
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, needle)) |start| : (from = start + 1) {
        if (start >= never.len and
            std.ascii.eqlIgnoreCase(text[start - never.len .. start], never))
        {
            continue;
        }
        return true;
    }
    return false;
}

test "codemode description: structural integrity guards against prompt truncation and regressions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const forms = [_]Options{
        .{ .form = .main },
        .{ .form = .orchestrator },
        .{ .form = .subagent, .report = true },
        .{ .form = .subagent, .report = false },
        .{ .form = .oracle },
    };
    for (forms) |opts| {
        const desc = try build(arena, opts);
        try testing.expect(has_balanced_delimiters(desc));
        try testing.expect(!has_forbidden_lua_tostring(desc));
        // Edit recipes must teach tagged [=e[...]=e], never legacy [=[...]=].
        try testing.expect(std.mem.find(u8, desc, "replace=[=[") == null);
        try testing.expect(std.mem.find(u8, desc, "before|after=[=[") == null);
        try testing.expect(std.mem.find(u8, desc, "[===[") == null);
        // Top rules block retains its stop rule opening.
        try testing.expect(std.mem.find(
            u8,
            desc,
            "Failed run/git halts next effect",
        ) != null);
    }

    // Main and orchestrator delegation blocks keep their non-polling and wait contracts intact.
    const main_desc = try build(arena, .{ .form = .main });
    // Sanity bounds only (Lesson 426: no bloat cap; correctness > speed > tokens).
    try testing.expect(main_desc.len >= 6_000 and main_desc.len <= 24_000);
    try testing.expect(std.mem.find(
        u8,
        main_desc,
        "workflow.catalog{match?,tag?,tier?=\"project\"|\"user\"|\"bundled\"}",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        main_desc,
        "workflow.start{name|path|code,args?,model?,effort?,models?,context?=",
    ) != null);
    try testing.expect(std.mem.find(u8, main_desc, "cwd?, timeout?") != null);
    try testing.expect(std.mem.find(u8, main_desc, "ALWAYS tagged [=x[...]=x]") != null);
    try testing.expect(std.mem.find(u8, main_desc, "48KiB") != null);
    try testing.expect(std.mem.find(u8, main_desc, "try(json.decode(s)):or_else(fb)") != null);
    try testing.expect(std.mem.find(u8, main_desc, "check{") == null);
    try testing.expect(std.mem.find(u8, main_desc, "tests{") == null);
    try testing.expect(std.mem.find(u8, main_desc, "into=\"<dir|file>\"") != null);
    try testing.expect(std.mem.find(u8, main_desc, "- Never used, in the whole ") != null);
    try testing.expect(std.mem.find(u8, main_desc, "NEVER poll") != null);
    try testing.expect(std.mem.find(u8, main_desc, "schema=true") != null);
    try testing.expect(std.mem.find(u8, main_desc, "re.find_all(s,pat,flags?)->list") != null);
    try testing.expect(std.mem.find(u8, main_desc, ":or_else(fb|fn)") != null);
    try testing.expect(std.mem.find(u8, main_desc, "json=true -> {path,data,json,content,text}") != null);
    try testing.expect(std.mem.find(u8, main_desc, ":rename(new,") != null);
    try testing.expect(std.mem.find(u8, main_desc, ":slice(first,last?)->str") != null);
    try testing.expect(std.mem.find(u8, main_desc, ":agg(group?=") != null);
    try testing.expect(std.mem.find(u8, main_desc, "|workflow") != null);
    try testing.expect(std.mem.find(u8, main_desc, "re.match(s,pat,init?,flags?)->str|c1,c2|nil") != null);
    try testing.expect(std.mem.find(u8, main_desc, "variable-length lookbehind OK") != null);
    try testing.expect(std.mem.find(u8, main_desc, ":reduce") != null);
    try testing.expect(std.mem.find(u8, main_desc, "store(k,v)/load(k)") != null);
    // Guard against regressions found in the codemode audits & 10 probe loops.
    try testing.expect(std.mem.find(u8, main_desc, "jsonl=true -> {rows,items,content,text}") != null);
    try testing.expect(std.mem.find(u8, main_desc, "select?, group?, agg?, order?, limit?") == null);
    try testing.expect(std.mem.find(u8, main_desc, "Shared QueryOpts") == null);
    try testing.expect(std.mem.find(u8, main_desc, "-> #ref:Collection") != null);
    try testing.expect(std.mem.find(u8, main_desc, "now, send one exact script. If you") != null);
    try testing.expect(std.mem.find(u8, main_desc, "never re-run") != null);
    try testing.expect(std.mem.find(u8, main_desc, ":where(fn(r))") != null);
    try testing.expect(std.mem.find(u8, main_desc, "any-of list") != null);
    try testing.expect(std.mem.find(u8, main_desc, "(:sort_by)") == null);
    try testing.expect(std.mem.find(u8, main_desc, "(:take)") == null);
    try testing.expect(std.mem.find(u8, main_desc, "(:join_by)") == null);
    try testing.expect(std.mem.find(
        u8,
        main_desc,
        "workflow.start{name|path|code,args?,model?,effort?,models?,context?=",
    ) != null);
    try testing.expect(std.mem.find(u8, main_desc, "workflow.wait{ids={...}") != null);
    try testing.expect(std.mem.find(u8, main_desc, "{path,dir,line,col?,text,match") != null);
    try testing.expect(std.mem.find(u8, main_desc, "extract?, multiline?, kinds?") != null);
    try testing.expect(std.mem.find(u8, main_desc, ":entries({leaves=true}?)") != null);
    try testing.expect(std.mem.find(u8, main_desc, "cmd=\"str\"|{...}") != null);
    try testing.expect(std.mem.find(
        u8,
        main_desc,
        "plan{title,steps={\"...\"}} | " ++
            "plan{step=N,state=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\"}",
    ) != null);
    const pos_edit = std.mem.find(u8, main_desc, "  positional (DEFAULT ").?;
    const anc_edit = std.mem.find(u8, main_desc, "  anchor/bulk (").?;
    try testing.expect(pos_edit < anc_edit);
    try testing.expect(std.mem.find(u8, main_desc, "multi-file/literal only") == null);

    const orch_desc = try build(arena, .{ .form = .orchestrator });
    try testing.expect(std.mem.find(u8, orch_desc, "NEVER poll") != null);
    try testing.expect(std.mem.find(
        u8,
        orch_desc,
        "msg{to?=parent,text}->{resumed?,text}",
    ) != null);

    // Adjacent layout: Query tools -> Collection -> Recipes -> Edit/FS/Exec -> Help.
    const q_pos = std.mem.find(u8, main_desc, "Query tools (").?;
    const c_pos = std.mem.find(u8, main_desc, "Collection (#ref:Collection").?;
    const r_pos = std.mem.find(u8, main_desc, "Recipes (1 call each):").?;
    const e_pos = std.mem.find(u8, main_desc, "Edit, FS & Exec tools:").?;
    try testing.expect(q_pos < c_pos and c_pos < r_pos and r_pos < e_pos);
    // AST-first priming: symbols{} precedes grep{} in Query tools, and Whole defs leads Recipes.
    const sym_pos = std.mem.find(u8, main_desc[q_pos..c_pos], "\n- symbols{").?;
    const grep_pos = std.mem.find(u8, main_desc[q_pos..c_pos], "\n- grep{").?;
    try testing.expect(sym_pos < grep_pos);
    const wd_pos = std.mem.find(u8, main_desc[r_pos..e_pos], "- Whole defs").?;
    const nu_pos = std.mem.find(u8, main_desc[r_pos..e_pos], "- Never used, in the whole ").?;
    try testing.expect(wd_pos < nu_pos);
    try testing.expect(std.mem.find(
        u8,
        main_desc,
        "expect=N = TOTAL replacements over all steps and files",
    ) != null);
}

test "codemode description: error forms, result states and the cuts of their recipes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const forms = [_]Options{
        .{ .form = .main },
        .{ .form = .orchestrator },
        .{ .form = .subagent, .report = true },
        .{ .form = .subagent, .report = true, .can_edit = false },
        .{ .form = .oracle },
    };
    const present = [_][]const u8{
        "try(expr) (1 expr, lazy special form)",
        "{ok=false,text,error,rows={},items={},lines={}}",
        "test r.ok == false",
        "pass expect=\"any\"",
        "pcall(f, x)",
        "parenthesize literals: ({\"a\",\"b\"}):map(f)",
        "on any list, string, tool result, or nil",
        "auto-unwrapping .rows/.items/.lines/.entries",
        "#ref:Collection",
        "#ref:where",
        ":select{\"a\", alias=\"col\"",
        ":agg(group?=",
        "ok iff exit==0, no throw",
        "jobs: help{load=\"waits\"}",
        "{path,dir,name,ext(no dot),lang,lines,bytes,mtime(epoch),kind,depth}",
        "one_of=defs:pluck(\"name\")",
        "`return {k=v}` (nil omitted",
        "Lua 5.4 over bare Ymir globals",
        "close both ]",
        ":next() | :all(max_pages?=32)",
        "help{db=\"session\"|\"project\"|\"planner\"|\"ymir\"}",
    };
    const absent = [_][]const u8{
        "no .exit field; emit .text",
        "ok = true when exit is 0;",
        "in key order",
        "with no ? are never nil",
        "local ok, r = pcall(fn, x)",
        "|ge|in (",
        "a plain list or a string has ok == nil",
        "a failed run or git inside try",
        "if a.ok and b.ok",
    };
    for (forms) |opts| {
        const desc = try build(arena, opts);
        for (present) |needle| {
            errdefer std.debug.print("missing in {t}: {s}\n", .{ opts.form, needle });
            try testing.expect(std.mem.find(u8, desc, needle) != null);
        }
        for (absent) |needle| {
            errdefer std.debug.print("present in {t}: {s}\n", .{ opts.form, needle });
            try testing.expect(std.mem.find(u8, desc, needle) == null);
        }
        try testing.expect(std.mem.find(u8, desc, "check{") == null);
        try testing.expect(std.mem.find(u8, desc, "tests{") == null);
        try testing.expect(std.mem.find(u8, desc, "- run{cmd=") != null);
    }

    // The edit form shows edit rules; read-only forms show read git and omit write edit rules.
    const edit_desc = try build(arena, .{ .form = .subagent, .report = true });
    try testing.expect(std.mem.find(u8, edit_desc, "replace=\"\" deletes") != null);
    try testing.expect(std.mem.find(u8, edit_desc, "\"\\n\" = 1 empty line") != null);
    for ([_]Options{
        .{ .form = .subagent, .report = true, .can_edit = false },
        .{ .form = .oracle },
    }) |opts| {
        const desc = try build(arena, opts);
        try testing.expect(std.mem.find(u8, desc, "- edit (") == null);
        try testing.expect(std.mem.find(
            u8,
            desc,
            "log/diff/show; string ops on .stdout",
        ) != null);
    }

    // With a capability off, no recipe keeps a call of it, and the try(expr) recipes stay.
    for ([_]Capability{ .shell, .git }) |cap| {
        var off: CapabilitySet = .empty;
        off.insert(cap);
        for ([_]bool{ true, false }) |can_edit| {
            const desc = try build(arena, .{
                .form = .subagent,
                .report = true,
                .can_edit = can_edit,
                .disabled_caps = off,
            });
            for (call_tokens(cap)) |token| try testing.expect(!has_call_token(desc, token));
            try testing.expect(has_balanced_delimiters(desc));
            for ([_][]const u8{
                "- One scan, several answers:",
                "- Never used, in the whole repository; a use is a name in an import list",
            }) |recipe| try testing.expect(std.mem.find(u8, desc, recipe) != null);
        }
    }

    // plan{} stub is on main; full schema/actions live behind help{load="plan"}.
    {
        const desc = try build(arena, .{ .form = .main });
        for ([_][]const u8{
            "help{load=\"plan\"}",
            "plan{title,steps={\"...\"}}",
            "plan{step=N,state=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\"}",
        }) |needle| {
            errdefer std.debug.print("missing: {s}\n", .{needle});
            try testing.expect(std.mem.find(u8, desc, needle) != null);
        }
    }

    // done{}: compact pass rule & signature("done") pointer are in each done example set.
    for ([_]Options{
        .{ .form = .subagent, .report = true },
        .{ .form = .subagent, .report = true, .done_profile = .{ .task = .review } },
    }) |opts| {
        const done_desc = try build(arena, opts);
        try testing.expect(std.mem.find(
            u8,
            done_desc,
            "pass after file changes needs >=1 exit-0 check & 0 failed checks",
        ) != null);
        try testing.expect(std.mem.find(
            u8,
            done_desc,
            "signature(\"done\")",
        ) != null);
    }
    const eval_desc = try build(arena, .{
        .form = .subagent,
        .report = true,
        .done_profile = .{ .task = .eval },
    });
    try testing.expect(std.mem.find(u8, eval_desc, "pass after file changes") == null);
    try testing.expect(std.mem.find(u8, eval_desc, "signature(\"done\")") != null);
}

test "codemode description: dynamic check and tests projection respects capabilities" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const both = try build(arena, .{
        .form = .main,
        .has_check = true,
        .has_tests = true,
    });
    try testing.expect(std.mem.find(u8, both, "- check{paths?} -> {ok,report,text,items}") != null);
    try testing.expect(std.mem.find(u8, both, "- tests{packages?, names?, seconds?} -> ") != null);
    try testing.expect(std.mem.find(u8, both, "- Edit + verify in 1 call:") != null);
    try testing.expect(has_balanced_delimiters(both));
    try testing.expect(!has_forbidden_lua_tostring(both));
    // Verify zero frequency markers (MUST/CRITICAL) on any check/tests line.
    var it = std.mem.splitScalar(u8, both, '\n');
    while (it.next()) |line| {
        const has_marker = std.mem.find(u8, line, "MUST") != null or
            std.mem.find(u8, line, "CRITICAL") != null;
        if (has_marker) try testing.expect(std.mem.find(u8, line, "tests{") == null);
    }

    // Disabling shell drops check{} and tests{} too.
    const no_shell = try build(arena, .{
        .form = .main,
        .has_check = true,
        .has_tests = true,
        .disabled_caps = CapabilitySet.initOne(.shell),
    });
    try testing.expect(std.mem.find(u8, no_shell, "- check{paths?}") == null);
    try testing.expect(std.mem.find(u8, no_shell, "- tests{packages?") == null);
    try testing.expect(std.mem.find(u8, no_shell, "- Verify (prefer over run{}):") == null);

    // Closed-world plan state enum and FP/loop guards stay intact.
    try testing.expect(std.mem.find(
        u8,
        both,
        "state=\"todo\"|\"active\"|\"done\"|\"skipped\"|\"blocked\"",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        both,
        "(More: help{load=\"data\"})",
    ) != null);
    try testing.expect(std.mem.find(u8, both, ":reduce(init, fn(acc,x,i))->acc") != null);
    try testing.expect(std.mem.find(u8, both, "while char/token scanners") != null);
    try testing.expect(std.mem.find(u8, both, "acc[#acc+1]=x inside :reduce OK") != null);
    try testing.expect(std.mem.find(u8, both, "always {}, never nil") != null);
    try testing.expect(std.mem.find(u8, both, "tbl/fn gets cap1..") != null);
    try testing.expect(std.mem.find(u8, both, "s:re_gsub->str") != null);
    try testing.expect(std.mem.find(u8, both, "icase?") != null);
    try testing.expect(std.mem.find(u8, both, "server-side semi/anti join pushdown") != null);
    try testing.expect(std.mem.find(u8, both, "cached 1x pushdown scan") != null);
    try testing.expect(std.mem.find(u8, both, "any={{a=1},{b=2}}") != null);
    try testing.expect(std.mem.find(u8, both, ":extend{") != null);
    try testing.expect(std.mem.find(u8, both, "within=\"7d\"") != null);
    try testing.expect(std.mem.find(u8, both, ":top_per(") != null);
    try testing.expect(std.mem.find(u8, both, ":parse_files(") != null);
    try testing.expect(std.mem.find(u8, both, ":sections(") != null);
    try testing.expect(std.mem.find(u8, both, ":extract(") != null);
    try testing.expect(std.mem.find(u8, both, "positional N#tag edits={}") != null);
    try testing.expect(std.mem.find(u8, both, "find/with+expect=1") != null);
    try testing.expect(std.mem.find(u8, both, "check_ok=true") == null);
    try testing.expect(std.mem.find(
        u8,
        both,
        "defs regex grep->symbols{name={...}, body=true}",
    ) != null);
    try testing.expect(std.mem.find(u8, both, "cached 1x pushdown scan") != null);
    try testing.expect(std.mem.find(
        u8,
        both,
        ":slice(first,last?)->str (lines, NOT list; :sub for chars)",
    ) != null);
    try testing.expect(std.mem.find(u8, both, "xs[N] returns row N like .rows[N]/:first()") != null);
    try testing.expect(std.mem.find(u8, both, "no extract/lookaround/named") != null);
}
